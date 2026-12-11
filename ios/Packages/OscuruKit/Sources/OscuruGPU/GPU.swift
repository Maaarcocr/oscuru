import CWebGPU
import Foundation

/// What went wrong on the graphics processor.
public enum GPUError: Error, CustomStringConvertible, Sendable, Equatable {
    /// There is no graphics processor the renderer can use (or its library is missing).
    case unavailable(String)
    /// A kernel or a call was invalid: a mistake in the code, never in the photo.
    case invalid(String)
    /// The graphics processor had no room for what was asked.
    case outOfMemory(String)
    /// The device stopped working (a driver reset, the app sent to the background on some
    /// systems). Work asked for after this starts again on a new device.
    case lost(String)

    public var description: String {
        switch self {
        case .unavailable(let message): "No graphics processor: \(message)"
        case .invalid(let message): "Invalid graphics work: \(message)"
        case .outOfMemory(let message): "The graphics processor ran out of memory: \(message)"
        case .lost(let message): "The graphics processor was lost: \(message)"
        }
    }
}

/// The graphics processor, through WebGPU: one device, its queue, and the kernels compiled for
/// it. Safe to use from any thread. Work is recorded as `Commands` and run with `run`, which
/// submits it as one command buffer and waits for it; runs from different threads take turns.
public final class GPU: @unchecked Sendable {
    let instance: WGPUInstance
    let adapter: WGPUAdapter
    let device: WGPUDevice
    let queue: WGPUQueue

    /// The adapter's name, such as "Apple A18 Pro GPU" or "llvmpipe".
    public let name: String
    /// "Metal", "Vulkan", …
    public let backend: String
    public let limits: Limits
    /// Whether kernels may use `f16` arithmetic (`enable f16;`).
    public let hasF16: Bool
    /// Whether GPU timestamps can be taken around passes, for profiling.
    public let hasTimestamps: Bool
    /// Whether a buffer may be both written by kernels and mapped by the processor (wgpu's
    /// mappable primary buffers, for memory both share): pictures are then packed straight into
    /// memory the processor reads (`RunWays.Readback.packed`).
    public let hasMappableStorage: Bool

    public struct Limits: Sendable {
        public var maxTextureDimension2D: Int
        public var maxTextureDimension3D: Int
        public var maxTextureArrayLayers: Int
        public var maxBufferSize: Int
        public var maxStorageBufferBindingSize: Int
        public var maxComputeWorkgroupStorageSize: Int
        public var maxComputeInvocationsPerWorkgroup: Int
        public var minUniformBufferOffsetAlignment: Int
    }

    /// One run at a time: WebGPU's error scopes belong to the device, so a run's errors are its own.
    private let lock = NSLock()
    private let state: DeviceState
    /// What this device's textures and buffers take.
    let memory = MemoryUse()
    /// The profile that the work `profiled` runs records into, and the device it profiles: bound
    /// for that work alone (its thread), so what other threads give the device meanwhile, such as
    /// other photos drawing while the speed test runs, is neither counted nor timed kernel by kernel.
    @TaskLocal private static var profiles: Profiling?

    private struct Profiling: Sendable {
        let device: ObjectIdentifier
        let profile: GPUProfile
    }

    /// The profile the calling work records into on this device, while `profiled` runs it.
    var profiling: GPUProfile? {
        guard let bound = GPU.profiles, bound.device == ObjectIdentifier(self) else { return nil }
        return bound.profile
    }
    private let kernelLock = NSLock()
    private var kernels: [String: Kernel] = [:]
    /// The buffers pictures are read back into, kept from run to run.
    let readables = ReadableBuffers()

    /// How the work this task runs finishes (`RunWays`): the app's runs take the defaults, and the
    /// speed test binds others to compare them.
    @TaskLocal public static var runWays = RunWays()

    private init(
        instance: WGPUInstance, adapter: WGPUAdapter, device: WGPUDevice, state: DeviceState, hasF16: Bool, hasTimestamps: Bool, hasMappableStorage: Bool
    ) {
        self.instance = instance
        self.adapter = adapter
        self.device = device
        self.state = state
        self.hasF16 = hasF16
        self.hasTimestamps = hasTimestamps
        self.hasMappableStorage = hasMappableStorage
        queue = wgpuDeviceGetQueue(device)
        var info = WGPUAdapterInfo()
        wgpuAdapterGetInfo(adapter, &info)
        name = info.device.string.isEmpty ? info.description.string : info.device.string
        backend = GPU.backendName(info.backendType)
        wgpuAdapterInfoFreeMembers(info)
        var supported = CWebGPULimits()
        wgpuDeviceGetLimits(device, &supported)
        limits = Limits(
            maxTextureDimension2D: Int(supported.maxTextureDimension2D), maxTextureDimension3D: Int(supported.maxTextureDimension3D),
            maxTextureArrayLayers: Int(supported.maxTextureArrayLayers),
            maxBufferSize: Int(supported.maxBufferSize), maxStorageBufferBindingSize: Int(supported.maxStorageBufferBindingSize),
            maxComputeWorkgroupStorageSize: Int(supported.maxComputeWorkgroupStorageSize),
            maxComputeInvocationsPerWorkgroup: Int(supported.maxComputeInvocationsPerWorkgroup),
            minUniformBufferOffsetAlignment: Int(supported.minUniformBufferOffsetAlignment))
    }

    deinit {
        wgpuQueueRelease(queue)
        wgpuDeviceRelease(device)
        wgpuAdapterRelease(adapter)
        wgpuInstanceRelease(instance)
        Unmanaged.passUnretained(state).release()
    }

    // MARK: Opening

    private static let sharedLock = NSLock()
    nonisolated(unsafe) private static var current: GPU?

    /// The device every renderer shares, opened the first time it is asked for and opened again
    /// after it was lost.
    public static func shared() throws -> GPU {
        try sharedLock.withLock {
            if let current, current.lostReason == nil { return current }
            let gpu = try GPU.open()
            current = gpu
            return gpu
        }
    }

    /// Opens the most capable graphics processor with everything the renderer uses.
    public static func open() throws -> GPU {
        guard let instance = wgpuCreateInstance(nil) else { throw GPUError.unavailable("WebGPU could not start") }
        var options = CWebGPURequestAdapterOptions()
        options.powerPreference = WGPUPowerPreference_HighPerformance
        let adapterBox = Box<(WGPUAdapter?, String)>((nil, ""))
        var adapterCallback = WGPURequestAdapterCallbackInfo()
        adapterCallback.mode = WGPUCallbackMode_AllowProcessEvents
        adapterCallback.userdata1 = Unmanaged.passUnretained(adapterBox).toOpaque()
        adapterCallback.callback = { status, adapter, message, userdata, _ in
            let box = Unmanaged<Box<(WGPUAdapter?, String)>>.fromOpaque(userdata!).takeUnretainedValue()
            box.value = (status == WGPURequestAdapterStatus_Success ? adapter : nil, message.string)
        }
        _ = wgpuInstanceRequestAdapter(instance, &options, adapterCallback)
        wgpuInstanceProcessEvents(instance)
        guard let adapter = adapterBox.value.0 else {
            wgpuInstanceRelease(instance)
            throw GPUError.unavailable(adapterBox.value.1.isEmpty ? "no adapter" : adapterBox.value.1)
        }

        // Everything the adapter allows, so large photos and big workgroups are never refused.
        var limits = CWebGPULimits()
        wgpuAdapterGetLimits(adapter, &limits)
        var features: [WGPUFeatureName] = []
        let hasF16 = wgpuAdapterHasFeature(adapter, WGPUFeatureName_ShaderF16) != 0
        if hasF16 { features.append(WGPUFeatureName_ShaderF16) }
        if wgpuAdapterHasFeature(adapter, WGPUFeatureName_Float32Filterable) != 0 { features.append(WGPUFeatureName_Float32Filterable) }
        let hasTimestamps = wgpuAdapterHasFeature(adapter, WGPUFeatureName_TimestampQuery) != 0
        if hasTimestamps { features.append(WGPUFeatureName_TimestampQuery) }
        let mappableStorage = WGPUFeatureName(rawValue: WGPUNativeFeature_MappablePrimaryBuffers.rawValue)
        let hasMappableStorage = wgpuAdapterHasFeature(adapter, mappableStorage) != 0
        if hasMappableStorage { features.append(mappableStorage) }

        let state = DeviceState()
        let statePointer = Unmanaged.passRetained(state).toOpaque()
        let deviceBox = Box<(WGPUDevice?, String)>((nil, ""))
        var descriptor = CWebGPUDeviceDescriptor()
        descriptor.deviceLostCallbackInfo.mode = WGPUCallbackMode_AllowSpontaneous
        descriptor.deviceLostCallbackInfo.userdata1 = statePointer
        descriptor.deviceLostCallbackInfo.callback = { _, reason, message, userdata, _ in
            let state = Unmanaged<DeviceState>.fromOpaque(userdata!).takeUnretainedValue()
            // Released on purpose when the device goes away with its GPU: not a loss.
            if reason == WGPUDeviceLostReason_Destroyed || reason == WGPUDeviceLostReason_CallbackCancelled { return }
            state.lose(message.string.isEmpty ? "reason \(reason.rawValue)" : message.string)
        }
        descriptor.uncapturedErrorCallbackInfo.userdata1 = statePointer
        descriptor.uncapturedErrorCallbackInfo.callback = { _, type, message, userdata, _ in
            let state = Unmanaged<DeviceState>.fromOpaque(userdata!).takeUnretainedValue()
            state.record(GPU.error(type, message.string))
        }
        let device: WGPUDevice? = features.withUnsafeBufferPointer { featureList in
            withUnsafePointer(to: &limits) { requiredLimits in
                descriptor.requiredFeatureCount = featureList.count
                descriptor.requiredFeatures = featureList.baseAddress
                descriptor.requiredLimits = requiredLimits
                var deviceCallback = WGPURequestDeviceCallbackInfo()
                deviceCallback.mode = WGPUCallbackMode_AllowProcessEvents
                deviceCallback.userdata1 = Unmanaged.passUnretained(deviceBox).toOpaque()
                deviceCallback.callback = { status, device, message, userdata, _ in
                    let box = Unmanaged<Box<(WGPUDevice?, String)>>.fromOpaque(userdata!).takeUnretainedValue()
                    box.value = (status == WGPURequestDeviceStatus_Success ? device : nil, message.string)
                }
                _ = wgpuAdapterRequestDevice(adapter, &descriptor, deviceCallback)
                wgpuInstanceProcessEvents(instance)
                return deviceBox.value.0
            }
        }
        guard let device else {
            Unmanaged<DeviceState>.fromOpaque(statePointer).release()
            wgpuAdapterRelease(adapter)
            wgpuInstanceRelease(instance)
            throw GPUError.unavailable(deviceBox.value.1.isEmpty ? "no device" : deviceBox.value.1)
        }
        return GPU(
            instance: instance, adapter: adapter, device: device, state: state, hasF16: hasF16, hasTimestamps: hasTimestamps,
            hasMappableStorage: hasMappableStorage)
    }

    /// Why the device stopped working, or nil while it works.
    public var lostReason: String? { state.lostReason }

    // MARK: Measuring

    /// What the renderer's textures and buffers on this device take now, in bytes.
    public var memoryInUse: Int { memory.now }
    /// The most they took at once since `resetMostMemory`.
    public var mostMemory: Int { memory.most }
    /// Starts counting `mostMemory` from what is taken now.
    public func resetMostMemory() { memory.resetMost() }

    /// Runs `work`, profiling each run of work it gives this device (`GPUProfile`): each kernel in
    /// a pass of its own, timed by the graphics processor where it can take timestamps, otherwise
    /// (or when asked, `byProcessorClock`) submitted alone and timed by the processor's clock.
    /// Without `kernels`, only how long work takes to record and submit, and in how many
    /// submissions, as it runs unprofiled. Work other threads give the device meanwhile runs as it
    /// would and is left out.
    public func profiled<T>(kernels: Bool = true, byProcessorClock: Bool = false, _ work: () throws -> T) rethrows -> (result: T, profile: GPUProfile) {
        let profile = GPUProfile()
        if !kernels {
            profile.timingNoKernels()
        } else if byProcessorClock || !hasTimestamps {
            profile.clockedByProcessor()
        }
        let result = try GPU.$profiles.withValue(Profiling(device: ObjectIdentifier(self), profile: profile)) { try work() }
        return (result, profile)
    }

    static func backendName(_ type: WGPUBackendType) -> String {
        switch type {
        case WGPUBackendType_Metal: "Metal"
        case WGPUBackendType_Vulkan: "Vulkan"
        case WGPUBackendType_D3D12: "Direct3D 12"
        case WGPUBackendType_OpenGL: "OpenGL"
        case WGPUBackendType_OpenGLES: "OpenGL ES"
        case WGPUBackendType_WebGPU: "WebGPU"
        default: "other (\(type.rawValue))"
        }
    }

    static func error(_ type: WGPUErrorType, _ message: String) -> GPUError {
        switch type {
        case WGPUErrorType_OutOfMemory: .outOfMemory(message)
        case WGPUErrorType_Validation: .invalid(message)
        default: .invalid("error \(type.rawValue): \(message)")
        }
    }

    // MARK: Errors

    /// Runs `work` inside error scopes, turning anything WebGPU reports into a thrown error.
    func checked<T>(_ what: String, _ work: () throws -> T) throws -> T {
        if let lost = state.lostReason { throw GPUError.lost(lost) }
        // wgpu-native has no internal-error scope (it panics on one); internal errors reach the
        // uncaptured-error callback instead.
        wgpuDevicePushErrorScope(device, WGPUErrorFilter_OutOfMemory)
        wgpuDevicePushErrorScope(device, WGPUErrorFilter_Validation)
        var result: Result<T, Error>
        do { result = .success(try work()) } catch { result = .failure(error) }
        var reported: GPUError?
        for _ in 0..<2 {
            if let error = popErrorScope(), reported == nil { reported = error }
        }
        if let lost = state.lostReason { throw GPUError.lost(lost) }
        if let reported {
            switch reported {
            case .invalid(let message): throw GPUError.invalid("\(what): \(message)")
            case .outOfMemory(let message): throw GPUError.outOfMemory("\(what): \(message)")
            default: throw reported
            }
        }
        return try result.get()
    }

    private func popErrorScope() -> GPUError? {
        let box = Box<GPUError?>(nil)
        var callback = WGPUPopErrorScopeCallbackInfo()
        callback.mode = WGPUCallbackMode_AllowProcessEvents
        callback.userdata1 = Unmanaged.passUnretained(box).toOpaque()
        callback.callback = { status, type, message, userdata, _ in
            let box = Unmanaged<Box<GPUError?>>.fromOpaque(userdata!).takeUnretainedValue()
            guard status == WGPUPopErrorScopeStatus_Success, type != WGPUErrorType_NoError else { return }
            box.value = GPU.error(type, message.string)
        }
        _ = wgpuDevicePopErrorScope(device, callback)
        wgpuInstanceProcessEvents(instance)
        return box.value
    }

    // MARK: Kernels

    /// A compute kernel from WGSL source, compiled once and kept. `//! include "name"` lines
    /// bring in OscuruGPU's shared WGSL (`Kernels/name.wgsl`).
    public func kernel(_ source: String, entry: String = "main", label: String? = nil) throws -> Kernel {
        let key = "\(entry)\u{0}\(source)"
        if let cached = kernelLock.withLock({ kernels[key] }) { return cached }
        let resolved = try KernelLibrary.resolveIncludes(source)
        let size = try KernelLibrary.workgroupSize(of: entry, in: resolved)
        let name = label ?? entry
        let kernel: Kernel = try lock.withLock {
            try checked("compiling \(name)") {
                let module: WGPUShaderModule? = withStringView(resolved) { code in
                    var wgsl = WGPUShaderSourceWGSL()
                    wgsl.chain.sType = WGPUSType_ShaderSourceWGSL
                    wgsl.code = code
                    // The whole struct, seen through its first member: WebGPU reads `code` past the
                    // chain. (A pointer to `wgsl.chain` alone need not have the rest beside it, and
                    // in an optimised build it does not.)
                    return withUnsafeMutablePointer(to: &wgsl) { source in
                        withStringView(name) { label in
                            var descriptor = WGPUShaderModuleDescriptor()
                            descriptor.nextInChain = UnsafeMutableRawPointer(source).assumingMemoryBound(to: WGPUChainedStruct.self)
                            descriptor.label = label
                            return wgpuDeviceCreateShaderModule(device, &descriptor)
                        }
                    }
                }
                guard let module else { throw GPUError.invalid("\(name) could not be compiled") }
                defer { wgpuShaderModuleRelease(module) }
                let pipeline: WGPUComputePipeline? = withStringView(entry) { entryPoint in
                    withStringView(name) { label in
                        var descriptor = WGPUComputePipelineDescriptor()
                        descriptor.label = label
                        descriptor.compute.module = module
                        descriptor.compute.entryPoint = entryPoint
                        return wgpuDeviceCreateComputePipeline(device, &descriptor)
                    }
                }
                guard let pipeline else { throw GPUError.invalid("\(name) could not be made a pipeline") }
                return Kernel(pipeline: Pipeline(pipeline), workgroupSize: size, label: name)
            }
        }
        kernelLock.withLock { kernels[key] = kernel }
        return kernel
    }

    /// A kernel from OscuruGPU's own library: `Kernels/<file>.wgsl`, with each `{{NAME}}` in it
    /// replaced by `constants[NAME]` (a storage format, say), so one file serves several variants.
    public func kernel(file: String, entry: String = "main", constants: [String: String] = [:]) throws -> Kernel {
        let source = try KernelLibrary.substitute(try KernelLibrary.source(file), constants)
        let variant = constants.keys.sorted().map { "\($0)=\(constants[$0]!)" }.joined(separator: ",")
        return try kernel(source, entry: entry, label: variant.isEmpty ? "\(file).\(entry)" : "\(file).\(entry)[\(variant)]")
    }

    // MARK: Resources

    /// A 2D picture on the graphics processor, its contents undefined until written.
    public func texture(width: Int, height: Int, format: PixelFormat, label: String = "") throws -> Texture {
        try makeTexture(width: width, height: height, depth: 1, dimension: WGPUTextureDimension_2D, format: format, label: label)
    }

    /// A 3D table on the graphics processor, `size`³ entries.
    public func texture3D(size: Int, format: PixelFormat = .rgba32Float, label: String = "") throws -> Texture {
        try makeTexture(width: size, height: size, depth: size, dimension: WGPUTextureDimension_3D, format: format, label: label)
    }

    /// `layers` pictures of one size and format, read as `texture_2d_array` and written as
    /// `texture_storage_2d_array`.
    public func textureArray(width: Int, height: Int, layers: Int, format: PixelFormat, label: String = "") throws -> Texture {
        guard layers <= limits.maxTextureArrayLayers else {
            throw GPUError.invalid("\(layers) layers are more than the graphics processor's \(limits.maxTextureArrayLayers)")
        }
        return try makeTexture(width: width, height: height, depth: layers, dimension: WGPUTextureDimension_2D, array: true, format: format, label: label)
    }

    private func makeTexture(
        width: Int, height: Int, depth: Int, dimension: WGPUTextureDimension, array: Bool = false, format: PixelFormat, label: String
    ) throws -> Texture {
        guard width > 0, height > 0, depth > 0 else { throw GPUError.invalid("a texture of \(width) × \(height) × \(depth)") }
        let largest = dimension == WGPUTextureDimension_3D ? limits.maxTextureDimension3D : limits.maxTextureDimension2D
        guard max(width, height, dimension == WGPUTextureDimension_3D ? depth : 1) <= largest else {
            throw GPUError.invalid("a texture of \(width) × \(height) is larger than the graphics processor's \(largest)")
        }
        let started = GPU.clock()
        defer { profiling?.add(making: GPU.clock() - started, texture: true) }
        return try lock.withLock {
            try checked("making \(label.isEmpty ? "a texture" : label)") {
                var descriptor = CWebGPUTextureDescriptor()
                descriptor.dimension = dimension
                descriptor.size = CWebGPUExtent3D(UInt32(width), UInt32(height), UInt32(depth))
                descriptor.format = format.wgpu
                descriptor.usage = format.usage
                let texture: WGPUTexture? = withStringView(label) { name in
                    descriptor.label = name
                    return wgpuDeviceCreateTexture(device, &descriptor)
                }
                guard let texture else { throw GPUError.outOfMemory("no room for a texture of \(width) × \(height)") }
                var view = CWebGPUTextureViewDescriptor()
                view.dimension = dimension == WGPUTextureDimension_3D
                    ? WGPUTextureViewDimension_3D : array ? WGPUTextureViewDimension_2DArray : WGPUTextureViewDimension_2D
                guard let textureView = wgpuTextureCreateView(texture, &view) else {
                    wgpuTextureRelease(texture)
                    throw GPUError.outOfMemory("no view of a texture of \(width) × \(height)")
                }
                return Texture(
                    texture: texture, view: textureView, width: width, height: height, depth: dimension == WGPUTextureDimension_3D ? depth : 1,
                    layers: dimension == WGPUTextureDimension_3D ? 1 : depth, isArray: array, format: format, memory: memory)
            }
        }
    }

    /// Memory on the graphics processor for data kernels read or write (`var<storage>`).
    public func buffer(bytes: Int, label: String = "") throws -> Buffer {
        let started = GPU.clock()
        defer { profiling?.add(making: GPU.clock() - started, texture: false) }
        return try lock.withLock {
            try checked("making \(label.isEmpty ? "a buffer" : label)") {
                try makeBuffer(bytes: bytes, usage: WGPUBufferUsage_Storage | WGPUBufferUsage_CopyDst | WGPUBufferUsage_CopySrc, label: label)
            }
        }
    }

    /// A buffer; the caller holds `lock` inside `checked`.
    func makeBuffer(bytes: Int, usage: WGPUBufferUsage, label: String) throws -> Buffer {
        // Sizes are rounded to 4 bytes, as copies need.
        let size = max(4, (bytes + 3) / 4 * 4)
        var descriptor = WGPUBufferDescriptor()
        descriptor.size = UInt64(size)
        descriptor.usage = usage
        let buffer: WGPUBuffer? = withStringView(label) { name in
            descriptor.label = name
            return wgpuDeviceCreateBuffer(device, &descriptor)
        }
        guard let buffer else { throw GPUError.outOfMemory("no room for a buffer of \(size) bytes") }
        return Buffer(buffer: buffer, size: size, memory: memory)
    }

    /// Writes rows of pixels into a texture: `bytes` holds `region`'s rows, top first, each
    /// `rowBytes` long (at least the region's width times the format's pixel size).
    public func write(_ bytes: UnsafeRawBufferPointer, rowBytes: Int, to texture: Texture, region: PixelRect? = nil, layer: Int = 0) throws {
        let region = region ?? PixelRect(x: 0, y: 0, width: texture.width, height: texture.height)
        guard region.width > 0, region.height > 0 else { return }
        guard region.x >= 0, region.y >= 0, region.maxX <= texture.width, region.maxY <= texture.height,
            rowBytes >= region.width * texture.format.bytesPerPixel, bytes.count >= rowBytes * (region.height - 1) + region.width * texture.format.bytesPerPixel
        else { throw GPUError.invalid("writing \(region) into a texture of \(texture.width) × \(texture.height)") }
        let started = GPU.clock()
        defer { profiling?.add(uploading: bytes.count, seconds: GPU.clock() - started) }
        try lock.withLock {
            try checked("writing a texture") {
                var destination = CWebGPUTexelCopyTextureInfo()
                destination.texture = texture.texture
                destination.origin = WGPUOrigin3D(x: UInt32(region.x), y: UInt32(region.y), z: UInt32(layer))
                var layout = CWebGPUTexelCopyBufferLayout()
                layout.bytesPerRow = UInt32(rowBytes)
                layout.rowsPerImage = UInt32(region.height)
                var size = CWebGPUExtent3D(UInt32(region.width), UInt32(region.height), 1)
                wgpuQueueWriteTexture(queue, &destination, bytes.baseAddress, bytes.count, &layout, &size)
            }
        }
    }

    /// Fills a whole 3D table from `values`: RGBA floats, `size`³ entries, x (red) fastest.
    public func write(table values: [Float], to texture: Texture) throws {
        guard texture.depth > 1, texture.format == .rgba32Float, values.count == texture.width * texture.height * texture.depth * 4 else {
            throw GPUError.invalid("a 3D table of \(values.count / 4) entries for \(texture.width)³")
        }
        let started = GPU.clock()
        defer { profiling?.add(uploading: values.count * 4, seconds: GPU.clock() - started) }
        try lock.withLock {
            try checked("writing a 3D table") {
                var destination = CWebGPUTexelCopyTextureInfo()
                destination.texture = texture.texture
                var layout = CWebGPUTexelCopyBufferLayout()
                layout.bytesPerRow = UInt32(texture.width * 16)
                layout.rowsPerImage = UInt32(texture.height)
                var size = CWebGPUExtent3D(UInt32(texture.width), UInt32(texture.height), UInt32(texture.depth))
                values.withUnsafeBytes { bytes in
                    wgpuQueueWriteTexture(queue, &destination, bytes.baseAddress, bytes.count, &layout, &size)
                }
            }
        }
    }

    /// Writes bytes into a buffer at `offset`.
    public func write(_ bytes: UnsafeRawBufferPointer, to buffer: Buffer, offset: Int = 0) throws {
        guard offset % 4 == 0, bytes.count % 4 == 0, offset + bytes.count <= buffer.size else {
            throw GPUError.invalid("writing \(bytes.count) bytes at \(offset) into a buffer of \(buffer.size)")
        }
        let started = GPU.clock()
        defer { profiling?.add(uploading: bytes.count, seconds: GPU.clock() - started) }
        try lock.withLock {
            try checked("writing a buffer") {
                wgpuQueueWriteBuffer(queue, buffer.buffer, UInt64(offset), bytes.baseAddress, bytes.count)
            }
        }
    }

    // MARK: Running

    /// Records work with `record`, runs it as one submission and waits until it is done. What it
    /// read back (`Commands.read`) is ready when this returns.
    public func run(_ label: String = "", _ record: (inout Commands) throws -> Void) throws {
        var commands = Commands()
        try record(&commands)
        try run(commands, label: label)
    }

    /// Runs recorded work and waits until it is done.
    public func run(_ commands: Commands, label: String = "") throws {
        guard !commands.operations.isEmpty else { return }
        let profile = profiling
        let ways = GPU.runWays
        // The kernel that packs 8-bit pictures read back, when they are and there are any.
        let packs = ways.readback == .packed && hasMappableStorage && commands.operations.contains {
            if case .read(let texture, _, let layer) = $0 { return GPU.packs(texture, layer: layer) }
            return false
        }
        let packer = packs ? try kernel(file: "pack", entry: "pack") : nil
        try lock.withLock {
            let commands = try packer.map { packer in try checked("packing pictures read back") { try packingReads(commands, with: packer) } } ?? commands
            if let profile, profile.byProcessorClock {
                try runClocked(commands, label: label, profile: profile, ways: ways)
                return
            }
            let submitted: Submitted = try checked(label.isEmpty ? "running work" : label) {
                try encodeAndSubmit(commands, label: label, profile: profile, ways: ways)
            }
            let reading = GPU.clock()
            try finish(submitted.readbacks)
            if let profile {
                profile.add(readingBack: GPU.clock() - reading)
                try record(submitted, in: profile)
            }
        }
    }

    /// Seconds on a steady clock, for timing work on the processor.
    static func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// How many times a kernel profiled by the processor's clock runs in its second submission.
    static let clockedRuns = 4

    /// Profiles work by the processor's clock (on a device that takes no timestamps): each piece of
    /// it is submitted alone and waited for, then each kernel once more alone and `clockedRuns`
    /// times in one submission. Its time is what the extra runs added, over their number:
    /// submitting and waiting cost the same in both, so they drop out. Both come after the first
    /// run, which alone pays for what is done once (WebGPU clearing a texture on its first use).
    /// (Every kernel only reads what it does not write, so running it again changes nothing.)
    /// Holding `lock`.
    private func runClocked(_ commands: Commands, label: String, profile: GPUProfile, ways: RunWays) throws {
        var readbacks: [Collected] = []
        func submit(_ operations: [Commands.Operation]) throws -> Submitted {
            var commands = Commands()
            commands.operations = operations
            return try checked(label.isEmpty ? "running work" : label) { try encodeAndSubmit(commands, label: label, profile: nil, ways: ways) }
        }
        for operation in commands.operations {
            let submitted = try submit([operation])
            readbacks += submitted.readbacks
            profile.add(recording: submitted.recording, submitting: submitted.submitting, waiting: submitted.waiting)
            guard case .dispatch(let kernel, _, _) = operation else { continue }
            let once = try submit([operation])
            let repeated = try submit(Array(repeating: operation, count: GPU.clockedRuns))
            let extra = (repeated.submitting + repeated.waiting) - (once.submitting + once.waiting)
            profile.add(kernel: kernel.label, seconds: Swift.max(0, extra / Double(GPU.clockedRuns - 1)))
        }
        let reading = GPU.clock()
        try finish(readbacks)
        profile.add(readingBack: GPU.clock() - reading)
    }
}

/// What the device callbacks report, kept apart from `GPU` so they can reach it safely.
final class DeviceState: @unchecked Sendable {
    private let lock = NSLock()
    private var lost: String?
    private var uncaptured: [GPUError] = []

    var lostReason: String? { lock.withLock { lost } }
    func lose(_ reason: String) { lock.withLock { lost = reason } }
    func record(_ error: GPUError) {
        lock.withLock {
            uncaptured.append(error)
            if uncaptured.count > 20 { uncaptured.removeFirst() }
        }
    }
    var errors: [GPUError] { lock.withLock { uncaptured } }
}

/// A value a C callback fills in.
final class Box<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

extension WGPUStringView {
    /// The string a view points to.
    var string: String {
        guard let data else { return "" }
        if length == CWebGPUStrlen() { return String(cString: data) }
        return data.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
            String(decoding: UnsafeBufferPointer(start: bytes, count: length), as: UTF8.self)
        }
    }
}

/// A string as WebGPU takes it, for as long as `body` runs.
func withStringView<T>(_ string: String, _ body: (WGPUStringView) throws -> T) rethrows -> T {
    try string.withCString { pointer in
        try body(WGPUStringView(data: pointer, length: strlen(pointer)))
    }
}
