import CWebGPU
import Foundation

/// How a texture keeps its pixels.
public enum PixelFormat: Sendable, Equatable, CaseIterable {
    /// 8-bit, 0–1: finished pictures (written by the output stage), masks uploaded from the platform.
    case rgba8Unorm
    /// One 8-bit channel, 0–1: masks uploaded from the platform (read only).
    case r8Unorm
    /// Half floats: working pictures. 11 bits of relative precision, values up to 65504.
    case rgba16Float
    /// Floats: tables and fields where precision matters more than room.
    case rgba32Float
    /// One float channel: single-channel fields (luminance, masks, guided-filter terms).
    case r32Float
    /// Two float channels.
    case rg32Float
    /// One half-float channel, read only: a raw file's mosaic (OscuruRaw).
    case r16Float

    public var bytesPerPixel: Int {
        switch self {
        case .rgba8Unorm: 4
        case .r8Unorm: 1
        case .rgba16Float: 8
        case .rgba32Float: 16
        case .r32Float: 4
        case .rg32Float: 8
        case .r16Float: 2
        }
    }

    /// Whether kernels can write it (`texture_storage_2d`). WebGPU's core formats only.
    public var isWritable: Bool { self != .r8Unorm && self != .r16Float }

    var wgpu: WGPUTextureFormat {
        switch self {
        case .rgba8Unorm: WGPUTextureFormat_RGBA8Unorm
        case .r8Unorm: WGPUTextureFormat_R8Unorm
        case .rgba16Float: WGPUTextureFormat_RGBA16Float
        case .rgba32Float: WGPUTextureFormat_RGBA32Float
        case .r32Float: WGPUTextureFormat_R32Float
        case .rg32Float: WGPUTextureFormat_RG32Float
        case .r16Float: WGPUTextureFormat_R16Float
        }
    }

    var usage: WGPUTextureUsage {
        var usage = WGPUTextureUsage_TextureBinding | WGPUTextureUsage_CopySrc | WGPUTextureUsage_CopyDst
        if isWritable { usage |= WGPUTextureUsage_StorageBinding }
        return usage
    }
}

/// A rectangle of whole pixels, from the top-left corner.
public struct PixelRect: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: Int { x + width }
    public var maxY: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    /// The part of this rectangle inside `other`.
    public func intersection(_ other: PixelRect) -> PixelRect {
        let left = max(x, other.x)
        let top = max(y, other.y)
        let right = min(maxX, other.maxX)
        let bottom = min(maxY, other.maxY)
        return PixelRect(x: left, y: top, width: max(0, right - left), height: max(0, bottom - top))
    }

    /// Grown by `margin` pixels on every side (shrunk for a negative margin).
    public func expanded(by margin: Int) -> PixelRect {
        PixelRect(x: x - margin, y: y - margin, width: width + 2 * margin, height: height + 2 * margin)
    }

    /// The smallest rectangle holding both.
    public func union(_ other: PixelRect) -> PixelRect {
        if isEmpty { return other }
        if other.isEmpty { return self }
        let left = min(x, other.x)
        let top = min(y, other.y)
        return PixelRect(x: left, y: top, width: max(maxX, other.maxX) - left, height: max(maxY, other.maxY) - top)
    }

    public var description: String { "\(width) × \(height) at (\(x), \(y))" }
}

/// A picture or table on the graphics processor. Freed when the last reference goes; work already
/// submitted that uses it finishes first.
public final class Texture: @unchecked Sendable {
    let texture: WGPUTexture
    let view: WGPUTextureView
    public let width: Int
    public let height: Int
    /// 1 for a picture; the table's size for a 3D table.
    public let depth: Int
    /// How many pictures an array holds (1 otherwise).
    public let layers: Int
    /// Whether it is read and written as an array of pictures.
    public let isArray: Bool
    public let format: PixelFormat

    /// The device's count of what its textures and buffers take, which this one leaves when it goes.
    private let memory: MemoryUse?
    /// The render's transients it was made among, which take it back once given back.
    weak var transients: Transients?

    init(
        texture: WGPUTexture, view: WGPUTextureView, width: Int, height: Int, depth: Int, layers: Int = 1, isArray: Bool = false, format: PixelFormat,
        memory: MemoryUse? = nil
    ) {
        self.texture = texture
        self.view = view
        self.width = width
        self.height = height
        self.depth = depth
        self.layers = layers
        self.isArray = isArray
        self.format = format
        self.memory = memory
        memory?.add(width * height * depth * layers * format.bytesPerPixel)
    }

    deinit {
        memory?.remove(bytes)
        wgpuTextureViewRelease(view)
        wgpuTextureRelease(texture)
    }

    public var bounds: PixelRect { PixelRect(x: 0, y: 0, width: width, height: height) }
    /// What it takes on the graphics processor.
    public var bytes: Int { width * height * depth * layers * format.bytesPerPixel }
}

/// Memory on the graphics processor for kernels' data.
public final class Buffer: @unchecked Sendable {
    let buffer: WGPUBuffer
    public let size: Int
    private let memory: MemoryUse?

    init(buffer: WGPUBuffer, size: Int, memory: MemoryUse? = nil) {
        self.buffer = buffer
        self.size = size
        self.memory = memory
        memory?.add(size)
    }

    deinit {
        memory?.remove(size)
        wgpuBufferRelease(buffer)
    }
}

/// What a device's textures and buffers take together, now and at most: for seeing how much
/// graphics memory a render needs.
final class MemoryUse: @unchecked Sendable {
    private let lock = NSLock()
    private var live = 0
    private var peak = 0

    func add(_ bytes: Int) {
        lock.withLock {
            live += bytes
            peak = max(peak, live)
        }
    }

    func remove(_ bytes: Int) { lock.withLock { live -= bytes } }

    var now: Int { lock.withLock { live } }
    var most: Int { lock.withLock { peak } }

    /// Starts counting the most from what is taken now.
    func resetMost() { lock.withLock { peak = live } }
}

/// A compiled pipeline, released with its last kernel.
final class Pipeline: @unchecked Sendable {
    let pipeline: WGPUComputePipeline
    /// Group 0's layout as the kernel declares it (WebGPU's automatic layout), or nil when the
    /// kernel takes nothing.
    let layout: WGPUBindGroupLayout?

    init(_ pipeline: WGPUComputePipeline) {
        self.pipeline = pipeline
        layout = wgpuComputePipelineGetBindGroupLayout(pipeline, 0)
    }

    deinit {
        if let layout { wgpuBindGroupLayoutRelease(layout) }
        wgpuComputePipelineRelease(pipeline)
    }
}

/// One entry point of a WGSL program, ready to dispatch.
public struct Kernel: Sendable {
    let pipeline: Pipeline
    /// Its `@workgroup_size`.
    public let workgroupSize: (x: Int, y: Int, z: Int)
    public let label: String
}
