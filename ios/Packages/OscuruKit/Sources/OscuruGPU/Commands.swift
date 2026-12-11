import CWebGPU
import Foundation

/// What a kernel is given, in the order of its `@binding`s in group 0.
public enum Binding: Sendable {
    /// Its parameters, a `var<uniform>` struct (see `Params`).
    case params(Params)
    /// A texture it reads (`texture_2d<f32>`, `texture_3d<f32>`).
    case texture(Texture)
    /// A texture it writes (`texture_storage_2d<…, write>`).
    case storage(Texture)
    /// Data it reads or writes (`var<storage>`).
    case buffer(Buffer)
}

/// A kernel's parameters, laid out as WGSL lays out a `var<uniform>` struct. Keep such structs to
/// 4-byte scalars, vec2s and vec4s (no vec3: its alignment differs from its size), and add the
/// members in the order the struct declares them.
public struct Params: Sendable, Equatable {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    private mutating func align(_ alignment: Int) {
        while bytes.count % alignment != 0 { bytes.append(0) }
    }

    private mutating func append<T>(_ value: T) {
        withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
    }

    public mutating func float(_ value: Float) {
        align(4)
        append(value)
    }

    public mutating func float(_ value: Double) { float(Float(value)) }

    public mutating func int(_ value: Int) {
        align(4)
        append(Int32(clamping: value))
    }

    public mutating func uint(_ value: Int) {
        align(4)
        append(UInt32(clamping: value))
    }

    public mutating func vec2(_ x: Float, _ y: Float) {
        align(8)
        append(x)
        append(y)
    }

    public mutating func ivec2(_ x: Int, _ y: Int) {
        align(8)
        append(Int32(clamping: x))
        append(Int32(clamping: y))
    }

    public mutating func vec4(_ x: Float, _ y: Float, _ z: Float, _ w: Float) {
        align(16)
        for value in [x, y, z, w] { append(value) }
    }

    public mutating func vec4(_ values: [Double]) {
        precondition(values.count <= 4)
        let padded = values.map(Float.init) + Array(repeating: 0, count: 4 - values.count)
        vec4(padded[0], padded[1], padded[2], padded[3])
    }

    public mutating func ivec4(_ x: Int, _ y: Int, _ z: Int, _ w: Int) {
        align(16)
        for value in [x, y, z, w] { append(Int32(clamping: value)) }
    }

    /// A rectangle as `vec4i(x, y, width, height)`: where a kernel works.
    public mutating func rect(_ rect: PixelRect) { ivec4(rect.x, rect.y, rect.width, rect.height) }

    /// A 3×3 matrix, row-major in Swift, as WGSL's `mat3x3<f32>` (columns padded to 16 bytes):
    /// `m * v` in WGSL is then the usual matrix times vector.
    public mutating func mat3(_ rows: [Double]) {
        precondition(rows.count == 9)
        align(16)
        for column in 0..<3 {
            for row in 0..<3 { append(Float(rows[row * 3 + column])) }
            append(Float(0))
        }
    }

    /// Size as the binding takes it: a multiple of 16.
    var paddedCount: Int { max(16, (bytes.count + 15) / 16 * 16) }
}

/// Pixels read back from a texture by a run, ready when the run returns.
public final class Readback: @unchecked Sendable {
    public let region: PixelRect
    public let format: PixelFormat
    /// The region's rows, top first, tightly packed.
    public internal(set) var data = Data()

    init(region: PixelRect, format: PixelFormat) {
        self.region = region
        self.format = format
    }

    /// The pixels as floats (four per pixel for RGBA formats, one for r32Float, two for rg32Float).
    public var floats: [Float] {
        switch format {
        case .rgba32Float, .r32Float, .rg32Float:
            return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        case .rgba16Float:
            return data.withUnsafeBytes { raw in raw.bindMemory(to: UInt16.self).map(Half.float) }
        case .rgba8Unorm, .r8Unorm:
            return data.map { Float($0) / 255 }
        }
    }
}

/// Work for the graphics processor, recorded first and then run by `GPU.run` as one submission.
public struct Commands: Sendable {
    enum Operation: @unchecked Sendable {
        case dispatch(Kernel, groups: (Int, Int, Int), bindings: [Binding])
        case copy(Texture, PixelRect, to: Texture, at: (x: Int, y: Int), layer: Int)
        case read(Texture, Readback, layer: Int)
        /// A buffer the work before wrote a readback's pixels into, rows without gaps.
        case collect(Buffer, Readback)
    }

    var operations: [Operation] = []

    public init() {}

    /// Runs `kernel` over `width` × `height` × `depth` invocations, rounded up to whole
    /// workgroups (kernels skip what falls outside their rectangle).
    public mutating func dispatch(_ kernel: Kernel, width: Int, height: Int = 1, depth: Int = 1, _ bindings: [Binding]) {
        let size = kernel.workgroupSize
        let groups = (
            (max(0, width) + size.x - 1) / size.x, (max(0, height) + size.y - 1) / size.y, (max(0, depth) + size.z - 1) / size.z
        )
        guard groups.0 > 0, groups.1 > 0, groups.2 > 0 else { return }
        operations.append(.dispatch(kernel, groups: groups, bindings: bindings))
    }

    /// Runs `kernel` once per pixel of `rect` (the kernel finds its rectangle in its params).
    public mutating func dispatch(_ kernel: Kernel, over rect: PixelRect, _ bindings: [Binding]) {
        dispatch(kernel, width: rect.width, height: rect.height, bindings)
    }

    /// Copies a rectangle of one texture into another of the same format (into one of its layers
    /// when it is an array).
    public mutating func copy(_ source: Texture, _ region: PixelRect? = nil, to destination: Texture, at origin: (x: Int, y: Int) = (0, 0), layer: Int = 0) {
        operations.append(.copy(source, region ?? source.bounds, to: destination, at: origin, layer: layer))
    }

    /// Reads a rectangle of a 2D texture (or of one layer of an array) back; its pixels are in the
    /// result once the run is done.
    public mutating func read(_ texture: Texture, _ region: PixelRect? = nil, layer: Int = 0) -> Readback {
        let readback = Readback(region: region ?? texture.bounds, format: texture.format)
        operations.append(.read(texture, readback, layer: layer))
        return readback
    }

    /// Adds work recorded elsewhere, to run after what is already here.
    public mutating func append(_ other: Commands) {
        operations += other.operations
    }

    /// How many kernels run.
    public var dispatchCount: Int {
        operations.reduce(0) { count, operation in
            if case .dispatch = operation { return count + 1 }
            return count
        }
    }
}

/// A picture read back by a run: the buffer it went into, that buffer's row length, and the kind of
/// kept buffer it goes back among once read (nil: made for the run alone).
struct Collected {
    let readback: Readback
    let buffer: Buffer
    let rowBytes: Int
    let kept: ReadableBuffers.Kind?
}

/// What a finished submission leaves to collect: the pixels it read back, and while profiling, the
/// timestamps written around its kernels.
struct Submitted {
    /// The pictures read back, to collect once the work is done.
    var readbacks: [Collected] = []
    /// The timed kernels' labels, in the order of their pairs of timestamps in `timestamps`.
    var timed: [String] = []
    /// The timestamps, two per timed kernel (before and after it), in the device's ticks.
    var timestamps: Buffer?
    /// Whether kernels ran that were not timed.
    var untimed = false
    /// Seconds recording the work, handing it to the device, and waiting for it (`GPUProfile.Phases`).
    var recording = 0.0
    var submitting = 0.0
    var waiting = 0.0
}

/// Timestamps the graphics processor writes, released with the last reference.
final class QuerySet {
    let querySet: WGPUQuerySet
    let count: Int

    init(querySet: WGPUQuerySet, count: Int) {
        self.querySet = querySet
        self.count = count
    }

    deinit { wgpuQuerySetRelease(querySet) }
}

extension GPU {
    /// The most kernels one submission times while profiling.
    static let maxTimedKernels = 2048

    /// Encodes `commands`, submits them and waits for them, the `ways` asked (`RunWays`). Called
    /// inside `checked`, holding `lock`. For a `profile` that times kernels by timestamps, each
    /// kernel gets a pass of its own with timestamps around it.
    func encodeAndSubmit(_ commands: Commands, label: String, profile: GPUProfile?, ways: RunWays) throws -> Submitted {
        let started = DispatchTime.now().uptimeNanoseconds
        var submitted = Submitted()
        var queries: QuerySet?
        if let profile, !profile.byProcessorClock {
            let dispatches = commands.dispatchCount
            submitted.untimed = !profile.timesKernels || !hasTimestamps || dispatches > GPU.maxTimedKernels
            let count = 2 * min(dispatches, GPU.maxTimedKernels)
            if profile.timesKernels, hasTimestamps, count > 0 {
                var descriptor = WGPUQuerySetDescriptor()
                descriptor.type = WGPUQueryType_Timestamp
                descriptor.count = UInt32(count)
                guard let made = withStringView("timestamps", { name -> WGPUQuerySet? in
                    descriptor.label = name
                    return wgpuDeviceCreateQuerySet(device, &descriptor)
                }) else { throw GPUError.outOfMemory("no room for \(count) timestamps") }
                queries = QuerySet(querySet: made, count: count)
            }
        }
        // Every dispatch's parameters in one buffer, each at an offset WebGPU allows.
        let alignment = max(256, limits.minUniformBufferOffsetAlignment)
        var arena = [UInt8]()
        var offsets: [Int] = []
        for case .dispatch(_, _, let bindings) in commands.operations {
            for case .params(let params) in bindings {
                while arena.count % alignment != 0 { arena.append(0) }
                offsets.append(arena.count)
                arena.append(contentsOf: params.bytes)
                arena.append(contentsOf: [UInt8](repeating: 0, count: params.paddedCount - params.bytes.count))
            }
        }
        var uniforms: Buffer?
        if !arena.isEmpty {
            let buffer = try makeBuffer(bytes: arena.count, usage: WGPUBufferUsage_Uniform | WGPUBufferUsage_CopyDst, label: "params")
            arena.withUnsafeBytes { bytes in wgpuQueueWriteBuffer(queue, buffer.buffer, 0, bytes.baseAddress, bytes.count) }
            uniforms = buffer
        }

        guard let encoder = withStringView(label, { name -> WGPUCommandEncoder? in
            var descriptor = WGPUCommandEncoderDescriptor()
            descriptor.label = name
            return wgpuDeviceCreateCommandEncoder(device, &descriptor)
        }) else { throw GPUError.invalid("no command encoder") }
        defer { wgpuCommandEncoderRelease(encoder) }

        var bindGroups: [WGPUBindGroup] = []
        defer { bindGroups.forEach { wgpuBindGroupRelease($0) } }
        var pass: WGPUComputePassEncoder?
        func endPass() {
            if let open = pass {
                wgpuComputePassEncoderEnd(open)
                wgpuComputePassEncoderRelease(open)
                pass = nil
            }
        }
        var nextOffset = 0
        for operation in commands.operations {
            switch operation {
            case .dispatch(let kernel, let groups, let bindings):
                var entries: [WGPUBindGroupEntry] = []
                for (index, binding) in bindings.enumerated() {
                    var entry = CWebGPUBindGroupEntry()
                    entry.binding = UInt32(index)
                    switch binding {
                    case .params(let params):
                        entry.buffer = uniforms?.buffer
                        entry.offset = UInt64(offsets[nextOffset])
                        entry.size = UInt64(params.paddedCount)
                        nextOffset += 1
                    case .texture(let texture), .storage(let texture):
                        entry.textureView = texture.view
                    case .buffer(let buffer):
                        entry.buffer = buffer.buffer
                        entry.offset = 0
                        entry.size = UInt64(buffer.size)
                    }
                    entries.append(entry)
                }
                let timed = queries.flatMap { $0.count > 2 * submitted.timed.count ? submitted.timed.count : nil }
                if let timed, let queries {
                    // A pass of its own, with a timestamp at each end.
                    endPass()
                    var writes = WGPUPassTimestampWrites()
                    writes.querySet = queries.querySet
                    writes.beginningOfPassWriteIndex = UInt32(2 * timed)
                    writes.endOfPassWriteIndex = UInt32(2 * timed + 1)
                    pass = withUnsafePointer(to: &writes) { timestamps in
                        var descriptor = CWebGPUComputePassDescriptor()
                        descriptor.timestampWrites = timestamps
                        return wgpuCommandEncoderBeginComputePass(encoder, &descriptor)
                    }
                    submitted.timed.append(kernel.label)
                } else if pass == nil {
                    var descriptor = CWebGPUComputePassDescriptor()
                    pass = wgpuCommandEncoderBeginComputePass(encoder, &descriptor)
                }
                guard let pass else { throw GPUError.invalid("no compute pass") }
                wgpuComputePassEncoderSetPipeline(pass, kernel.pipeline.pipeline)
                if !entries.isEmpty {
                    guard let layout = kernel.pipeline.layout else {
                        throw GPUError.invalid("\(kernel.label) takes no bindings, but was given \(entries.count)")
                    }
                    let group: WGPUBindGroup? = entries.withUnsafeBufferPointer { list in
                        var descriptor = WGPUBindGroupDescriptor()
                        descriptor.layout = layout
                        descriptor.entryCount = list.count
                        descriptor.entries = list.baseAddress
                        return wgpuDeviceCreateBindGroup(device, &descriptor)
                    }
                    guard let group else { throw GPUError.invalid("\(kernel.label): its bindings could not be made") }
                    bindGroups.append(group)
                    wgpuComputePassEncoderSetBindGroup(pass, 0, group, 0, nil)
                }
                wgpuComputePassEncoderDispatchWorkgroups(pass, UInt32(groups.0), UInt32(groups.1), UInt32(groups.2))
                if timed != nil { endPass() }
            case .copy(let source, let region, let destination, let origin, let layer):
                endPass()
                var from = CWebGPUTexelCopyTextureInfo()
                from.texture = source.texture
                from.origin = WGPUOrigin3D(x: UInt32(region.x), y: UInt32(region.y), z: 0)
                var to = CWebGPUTexelCopyTextureInfo()
                to.texture = destination.texture
                to.origin = WGPUOrigin3D(x: UInt32(origin.x), y: UInt32(origin.y), z: UInt32(layer))
                var size = CWebGPUExtent3D(UInt32(region.width), UInt32(region.height), 1)
                wgpuCommandEncoderCopyTextureToTexture(encoder, &from, &to, &size)
            case .read(let texture, let readback, let layer):
                endPass()
                let region = readback.region
                let rowBytes = (region.width * texture.format.bytesPerPixel + 255) / 256 * 256
                let keep = ways.readback != .newBuffer
                let buffer = try readable(bytes: rowBytes * region.height, kind: .copied, keep: keep)
                var from = CWebGPUTexelCopyTextureInfo()
                from.texture = texture.texture
                from.origin = WGPUOrigin3D(x: UInt32(region.x), y: UInt32(region.y), z: UInt32(layer))
                var to = CWebGPUTexelCopyBufferInfo()
                to.buffer = buffer.buffer
                to.layout.bytesPerRow = UInt32(rowBytes)
                to.layout.rowsPerImage = UInt32(region.height)
                var size = CWebGPUExtent3D(UInt32(region.width), UInt32(region.height), 1)
                wgpuCommandEncoderCopyTextureToBuffer(encoder, &from, &to, &size)
                submitted.readbacks.append(Collected(readback: readback, buffer: buffer, rowBytes: rowBytes, kept: keep ? .copied : nil))
            case .collect(let buffer, let readback):
                submitted.readbacks.append(
                    Collected(readback: readback, buffer: buffer, rowBytes: readback.region.width * readback.format.bytesPerPixel, kept: .packed))
            }
        }
        endPass()
        if let queries, !submitted.timed.isEmpty {
            let count = 2 * submitted.timed.count
            let resolved = try makeBuffer(bytes: count * 8, usage: WGPUBufferUsage_QueryResolve | WGPUBufferUsage_CopySrc, label: "timestamps")
            let readable = try makeBuffer(bytes: count * 8, usage: WGPUBufferUsage_MapRead | WGPUBufferUsage_CopyDst, label: "timestamps read")
            wgpuCommandEncoderResolveQuerySet(encoder, queries.querySet, 0, UInt32(count), resolved.buffer, 0)
            wgpuCommandEncoderCopyBufferToBuffer(encoder, resolved.buffer, 0, readable.buffer, 0, UInt64(count * 8))
            submitted.timestamps = readable
        }
        guard let commandBuffer = wgpuCommandEncoderFinish(encoder, nil) else { throw GPUError.invalid("the commands could not be finished") }
        defer { wgpuCommandBufferRelease(commandBuffer) }
        let submitting = DispatchTime.now().uptimeNanoseconds
        var submission = withUnsafePointer(to: commandBuffer) { wgpuQueueSubmitForIndex(queue, 1, $0) }
        let waiting = DispatchTime.now().uptimeNanoseconds
        if ways.pollsFinely {
            // Asked whether the work is done every twentieth of the time waited so far, between 50
            // microseconds and a millisecond: the answer comes at most about 5% late.
            while wgpuDevicePoll(device, 0, nil) == 0 {
                if let lost = lostReason { throw GPUError.lost(lost) }
                let waited = (DispatchTime.now().uptimeNanoseconds - waiting) / 1000
                usleep(UInt32(Swift.min(1000, Swift.max(50, waited / 20))))
            }
        } else {
            _ = wgpuDevicePoll(device, 1, &submission)
        }
        let done = DispatchTime.now().uptimeNanoseconds
        submitted.recording = Double(submitting - started) / 1e9
        submitted.submitting = Double(waiting - submitting) / 1e9
        submitted.waiting = Double(done - waiting) / 1e9
        return submitted
    }

    /// Adds a finished submission's times to `profile`. Holding `lock`.
    func record(_ submitted: Submitted, in profile: GPUProfile) throws {
        profile.add(recording: submitted.recording, submitting: submitted.submitting, waiting: submitted.waiting)
        if submitted.untimed { profile.missedTimestamps() }
        guard let timestamps = submitted.timestamps else { return }
        // Ticks to seconds.
        let period = Double(wgpuQueueGetTimestampPeriod(queue)) / 1e9
        try mapped(timestamps) { bytes in
            let ticks = bytes.bindMemory(to: UInt64.self, capacity: 2 * submitted.timed.count)
            for (index, kernel) in submitted.timed.enumerated() {
                let (begin, end) = (ticks[2 * index], ticks[2 * index + 1])
                profile.add(kernel: kernel, seconds: end > begin ? Double(end - begin) * period : 0)
            }
        }
    }

    /// Maps a readable buffer once the work writing it is done, and hands its bytes to `read`.
    func mapped(_ buffer: Buffer, _ read: (UnsafeRawPointer) throws -> Void) throws {
        let status = Box<WGPUMapAsyncStatus?>(nil)
        var callback = WGPUBufferMapCallbackInfo()
        callback.mode = WGPUCallbackMode_AllowProcessEvents
        callback.userdata1 = Unmanaged.passUnretained(status).toOpaque()
        callback.callback = { result, _, userdata, _ in
            Unmanaged<Box<WGPUMapAsyncStatus?>>.fromOpaque(userdata!).takeUnretainedValue().value = result
        }
        _ = wgpuBufferMapAsync(buffer.buffer, WGPUMapMode_Read, 0, buffer.size, callback)
        while status.value == nil {
            _ = wgpuDevicePoll(device, 1, nil)
            wgpuInstanceProcessEvents(instance)
            if let lost = lostReason { throw GPUError.lost(lost) }
        }
        guard status.value == WGPUMapAsyncStatus_Success, let bytes = wgpuBufferGetConstMappedRange(buffer.buffer, 0, buffer.size) else {
            throw GPUError.invalid("a buffer read back could not be mapped")
        }
        defer { wgpuBufferUnmap(buffer.buffer) }
        try read(bytes)
    }

    /// Maps the readbacks' buffers and copies their pixels out, then gives kept buffers back.
    /// Holding `lock`.
    func finish(_ readbacks: [Collected]) throws {
        for collected in readbacks {
            let readback = collected.readback
            let row = readback.region.width * readback.format.bytesPerPixel
            var data = Data(count: row * readback.region.height)
            try mapped(collected.buffer) { pixels in
                data.withUnsafeMutableBytes { out in
                    if collected.rowBytes == row {
                        out.baseAddress!.copyMemory(from: pixels, byteCount: row * readback.region.height)
                    } else {
                        for y in 0..<readback.region.height {
                            (out.baseAddress! + y * row).copyMemory(from: pixels + y * collected.rowBytes, byteCount: row)
                        }
                    }
                }
            }
            readback.data = data
            if let kind = collected.kept { readables.give(collected.buffer, kind: kind) }
        }
    }
}

/// IEEE half floats, read without the platform's Float16 (not on every platform Swift runs on).
enum Half {
    static func float(_ bits: UInt16) -> Float {
        let sign: UInt32 = UInt32(bits & 0x8000) << 16
        let exponent = Int((bits >> 10) & 0x1F)
        let mantissa = UInt32(bits & 0x3FF)
        if exponent == 0 {
            // Zero or subnormal.
            let value = Float(mantissa) * pow(2, -24)
            return sign != 0 ? -value : value
        }
        if exponent == 31 { return Float(bitPattern: sign | 0x7F80_0000 | (mantissa << 13)) }
        return Float(bitPattern: sign | (UInt32(exponent - 15 + 127) << 23) | (mantissa << 13))
    }

    /// The half nearest `value` (round to nearest even; overflow to infinity).
    static func bits(_ value: Float) -> UInt16 {
        let bits = value.bitPattern
        let sign = UInt16((bits >> 16) & 0x8000)
        let exponent = Int((bits >> 23) & 0xFF) - 127 + 15
        var mantissa = bits & 0x7F_FFFF
        if value.isNaN { return sign | 0x7E00 }
        if exponent >= 31 { return sign | 0x7C00 }
        if exponent <= 0 {
            if exponent < -10 { return sign }
            mantissa |= 0x80_0000
            let shift = UInt32(14 - exponent)
            var half = mantissa >> shift
            let remainder = mantissa & ((1 << shift) - 1)
            let halfway = UInt32(1) << (shift - 1)
            if remainder > halfway || (remainder == halfway && half & 1 == 1) { half += 1 }
            return sign | UInt16(half)
        }
        var half = UInt32(exponent) << 10 | (mantissa >> 13)
        let remainder = mantissa & 0x1FFF
        if remainder > 0x1000 || (remainder == 0x1000 && half & 1 == 1) { half += 1 }
        return sign | UInt16(truncatingIfNeeded: half)
    }
}
