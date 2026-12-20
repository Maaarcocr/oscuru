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
    let lock = NSLock()
    private let state: DeviceState

    /// A task-scoped observer for tests of texture reuse and mask uploads.
    enum ResourceEvent: Sendable { case texture, buffer, upload(Int) }
    @TaskLocal static var observeResources: (@Sendable (ResourceEvent) -> Void)?

    /// Bundled WGSL is immutable. Look it up before reading or specializing it. A caller
    /// supplying arbitrary text still needs the entire source as part of the key.
    private enum KernelKey: Hashable {
        case source(String, String)
        case library(String, String, [String: String])
        case raw(String, String, PixelFormat?, PixelFormat?)
    }

    private let kernelLock = NSLock()
    private var kernels: [KernelKey: Kernel] = [:]
    private var drawKernels: [String: DrawKernel] = [:]
    /// The buffers pictures are read back into, kept from run to run.
    let readables = ReadableBuffers()

    /// The compiled pipelines kept in `GPU.pipelineCacheFile`, when the library and device can keep them.
    private var pipelineCache: CWebGPUPipelineCache?
    /// The size of the data last written, so a compile that added nothing writes nothing.
    private var pipelineCacheSaved = 0
    /// Compiles since the start, so that a save waits for a quiet moment after the last of a run.
    private var compiles = 0

    private init(instance: WGPUInstance, adapter: WGPUAdapter, device: WGPUDevice, state: DeviceState, hasF16: Bool) {
        self.instance = instance
        self.adapter = adapter
        self.device = device
        self.state = state
        self.hasF16 = hasF16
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
        CWebGPUPipelineCacheRelease(pipelineCache)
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

    /// Where wgpu's own warnings and errors, the device chosen and a device's loss are told, for a
    /// host whose only record is a log (Android's logcat). Set before the first device is opened.
    nonisolated(unsafe) public static var log: (@Sendable (String) -> Void)? {
        didSet {
            guard log != nil else { return wgpuSetLogCallback(nil, nil) }
            wgpuSetLogCallback({ level, message, _ in
                let name = [WGPULogLevel_Error: "error", WGPULogLevel_Warn: "warning", WGPULogLevel_Info: "info"][level] ?? "debug"
                GPU.log?("GPU: wgpu \(name): \(message.string)")
            }, nil)
            wgpuSetLogLevel(WGPULogLevel_Warn)
        }
    }

    /// Where each kernel compiled and each submission run is told, with its time: for finding which
    /// step a phone's driver refuses. Nil (nothing told) unless a host asks.
    nonisolated(unsafe) public static var trace: (@Sendable (String) -> Void)?
    /// For finding where a render's time goes: when set, every step of a run is submitted and
    /// waited for on its own, and the time each kernel took in all is told here once the run is
    /// done. Slow; never on in use.
    nonisolated(unsafe) public static var profile: (@Sendable (String) -> Void)?
    /// With `profile`, also each step's own time, in order (where a chain of steps slows down).
    nonisolated(unsafe) public static var profileSteps = false

    /// Where to keep compiled pipelines between launches, so a kernel the driver compiled once (the
    /// renderer's takes seconds on a phone) opens at once next time; nil keeps none. Only where the
    /// wgpu-native build and device can (Oscuru's own build for Android, on Vulkan). The data says
    /// which adapter and driver made it, and other data starts an empty cache.
    nonisolated(unsafe) public static var pipelineCacheFile: URL?

    /// Whether this wgpu-native build can keep pipelines at all.
    static var canKeepPipelines: Bool { CWebGPUHasPipelineCaches() }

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
        let cacheFeature = WGPUFeatureName(rawValue: WGPUNativeFeature_PipelineCache.rawValue)
        let cacheFile = pipelineCacheFile.flatMap { CWebGPUHasPipelineCaches() && wgpuAdapterHasFeature(adapter, cacheFeature) != 0 ? $0 : nil }
        if cacheFile != nil { features.append(cacheFeature) }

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
            GPU.log?("GPU: device lost (reason \(reason.rawValue)): \(message.string)")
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
        let gpu = GPU(instance: instance, adapter: adapter, device: device, state: state, hasF16: hasF16)
        if let cacheFile {
            let data = (try? Data(contentsOf: cacheFile)) ?? Data()
            gpu.pipelineCache = data.withUnsafeBytes { CWebGPUUsePipelineCache(device, $0.baseAddress, $0.count) }
            gpu.pipelineCacheSaved = data.count
            log?("GPU: pipeline cache \(gpu.pipelineCache == nil ? "refused" : "opened"), \(data.count / 1024) KB kept")
        }
        if let log {
            var info = WGPUAdapterInfo()
            wgpuAdapterGetInfo(adapter, &info)
            log("GPU: opened \(gpu.name) on \(gpu.backend), driver \(info.description.string), vendor \(info.vendorID), f16 \(hasF16); "
                + "limits: 2D \(gpu.limits.maxTextureDimension2D), buffer \(gpu.limits.maxBufferSize), storage binding \(gpu.limits.maxStorageBufferBindingSize), "
                + "workgroup storage \(gpu.limits.maxComputeWorkgroupStorageSize), invocations \(gpu.limits.maxComputeInvocationsPerWorkgroup)")
            wgpuAdapterInfoFreeMembers(info)
        }
        return gpu
    }

    /// Why the device stopped working, or nil while it works.
    public var lostReason: String? { state.lostReason }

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
    /// A bilinear sampler (`Sampler`).
    public func linearSampler() throws -> Sampler { try Sampler(device: device) }

    public func kernel(_ source: String, entry: String = "main", label: String? = nil) throws -> Kernel {
        try kernel(.source(source, entry), entry: entry) { (source, label ?? entry) }
    }

    /// A named kernel from OscuruRaw's separate resource bundle.
    package func rawKernel(_ file: String, entry: String, format: PixelFormat?, second: PixelFormat?, source: () throws -> (String, String)) throws -> Kernel {
        try kernel(.raw(file, entry, format, second), entry: entry, source: source)
    }

    private func kernel(_ key: KernelKey, entry: String, source: () throws -> (String, String)) throws -> Kernel {
        if let cached = kernelLock.withLock({ kernels[key] }) { return cached }
        let (text, name) = try source()
        let resolved = try KernelLibrary.resolveIncludes(text)
        let size = try KernelLibrary.workgroupSize(of: entry, in: resolved)
        return try lock.withLock {
            // A second photo may have compiled the same variant while we waited.
            if let cached = kernelLock.withLock({ kernels[key] }) { return cached }
            let compiling = DispatchTime.now().uptimeNanoseconds
            GPU.trace?("GPU: compiling \(name)")
            defer { GPU.trace?("GPU: compiled \(name) in \((DispatchTime.now().uptimeNanoseconds - compiling) / 1_000_000) ms") }
            let kernel = try checked("compiling \(name)") {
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
            kernelLock.withLock { kernels[key] = kernel }
            schedulePipelineCacheSave()
            return kernel
        }
    }

    /// A program to draw over whole pictures (`DrawKernel`) from WGSL source with `vertex` and
    /// `fragment` entry points, writing to targets of `targets`' formats; compiled once and kept.
    public func drawKernel(_ source: String, targets: [PixelFormat], label: String) throws -> DrawKernel {
        let key = targets.map(\.wgsl).joined(separator: ",") + "\n" + source
        if let cached = kernelLock.withLock({ drawKernels[key] }) { return cached }
        let resolved = try KernelLibrary.resolveIncludes(source)
        return try lock.withLock {
            if let cached = kernelLock.withLock({ drawKernels[key] }) { return cached }
            let kernel = try checked("compiling \(label)") {
                let module: WGPUShaderModule? = withStringView(resolved) { code in
                    var wgsl = WGPUShaderSourceWGSL()
                    wgsl.chain.sType = WGPUSType_ShaderSourceWGSL
                    wgsl.code = code
                    return withUnsafeMutablePointer(to: &wgsl) { source in
                        withStringView(label) { name in
                            var descriptor = WGPUShaderModuleDescriptor()
                            descriptor.nextInChain = UnsafeMutableRawPointer(source).assumingMemoryBound(to: WGPUChainedStruct.self)
                            descriptor.label = name
                            return wgpuDeviceCreateShaderModule(device, &descriptor)
                        }
                    }
                }
                guard let module else { throw GPUError.invalid("\(label) could not be compiled") }
                defer { wgpuShaderModuleRelease(module) }
                var colourTargets = targets.map { format -> WGPUColorTargetState in
                    var target = CWebGPUColorTargetState()
                    target.format = format.wgpu
                    return target
                }
                let pipeline: WGPURenderPipeline? = withStringView("vertex") { vertex in
                    withStringView("fragment") { fragmentEntry in
                        withStringView(label) { name in
                            colourTargets.withUnsafeMutableBufferPointer { list in
                                var fragment = CWebGPUFragmentState()
                                fragment.module = module
                                fragment.entryPoint = fragmentEntry
                                fragment.targetCount = list.count
                                fragment.targets = UnsafePointer(list.baseAddress)
                                return withUnsafePointer(to: &fragment) { fragmentState in
                                    var descriptor = CWebGPURenderPipelineDescriptor()
                                    descriptor.label = name
                                    descriptor.vertex.module = module
                                    descriptor.vertex.entryPoint = vertex
                                    descriptor.fragment = fragmentState
                                    return wgpuDeviceCreateRenderPipeline(device, &descriptor)
                                }
                            }
                        }
                    }
                }
                guard let pipeline else { throw GPUError.invalid("\(label) could not be made a pipeline") }
                return DrawKernel(pipeline: DrawPipeline(pipeline), targets: targets, label: label)
            }
            kernelLock.withLock { drawKernels[key] = kernel }
            return kernel
        }
    }

    /// Saves the pipelines a second after the last compile of a run, away from the work that
    /// compiled them (a photo's first development compiles several, and each save took 30 to 40 ms
    /// on the Pixel 10 Pro, in that development's way). Reading a pipeline cache needs no hold on
    /// the device (Vulkan and Metal synchronize their caches themselves), so runs go on meanwhile.
    private func schedulePipelineCacheSave() {
        guard pipelineCache != nil, GPU.pipelineCacheFile != nil else { return }
        let run = kernelLock.withLock { compiles += 1; return compiles }
        GPU.cacheSaves.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.kernelLock.withLock({ self.compiles == run }) else { return }
            self.savePipelineCache()
        }
    }

    /// Saves the pipelines now, for tests.
    func savePipelineCacheNow() { GPU.cacheSaves.sync { savePipelineCache() } }

    /// Where pipeline caches are saved, one at a time.
    private static let cacheSaves = DispatchQueue(label: "oscuru.gpu.pipeline-cache", qos: .utility)

    /// Writes the compiled pipelines to `GPU.pipelineCacheFile` (whole, so a reader never sees half).
    private func savePipelineCache() {
        guard let pipelineCache, let file = GPU.pipelineCacheFile else { return }
        let size = CWebGPUPipelineCacheData(pipelineCache, nil, 0)
        guard size > 0, size != pipelineCacheSaved else { return }
        var data = Data(count: size)
        let written = data.withUnsafeMutableBytes { CWebGPUPipelineCacheData(pipelineCache, $0.baseAddress, size) }
        guard written == size else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            pipelineCacheSaved = size
            GPU.trace?("GPU: pipeline cache saved, \(size / 1024) KB")
        } catch {
            GPU.log?("GPU: pipeline cache not saved: \(error)")
        }
    }

    /// A kernel from OscuruGPU's own library: `Kernels/<file>.wgsl`, with each `{{NAME}}` in it
    /// replaced by `constants[NAME]` (a storage format, say), so one file serves several variants.
    public func kernel(file: String, entry: String = "main", constants: [String: String] = [:]) throws -> Kernel {
        try kernel(.library(file, entry, constants), entry: entry) {
            let source = try KernelLibrary.substitute(try KernelLibrary.source(file), constants)
            let variant = constants.keys.sorted().map { "\($0)=\(constants[$0]!)" }.joined(separator: ",")
            return (source, variant.isEmpty ? "\(file).\(entry)" : "\(file).\(entry)[\(variant)]")
        }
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
        GPU.observeResources?(.texture)
        return try lock.withLock {
            try checked("making \(label.isEmpty ? "a texture" : label)") {
                var descriptor = CWebGPUTextureDescriptor()
                descriptor.dimension = dimension
                descriptor.size = CWebGPUExtent3D(UInt32(width), UInt32(height), UInt32(depth))
                descriptor.format = format.wgpu
                // A 2D texture is also something to draw into: the graphics library clears a new
                // texture before its first use, and it does so far faster with a render pass than
                // by copying zeros into it (about 150 ms for a 12-megapixel development on a Mac).
                descriptor.usage = format.usage | (dimension == WGPUTextureDimension_2D ? WGPUTextureUsage_RenderAttachment : 0)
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
                    layers: dimension == WGPUTextureDimension_3D ? 1 : depth, isArray: array, format: format)
            }
        }
    }

    /// Memory on the graphics processor for data kernels read or write (`var<storage>`).
    public func buffer(bytes: Int, label: String = "") throws -> Buffer {
        GPU.observeResources?(.buffer)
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
        return Buffer(buffer: buffer, size: size)
    }

    /// Writes rows of pixels into a texture: `bytes` holds `region`'s rows, top first, each
    /// `rowBytes` long (at least the region's width times the format's pixel size).
    public func write(_ bytes: UnsafeRawBufferPointer, rowBytes: Int, to texture: Texture, region: PixelRect? = nil, layer: Int = 0) throws {
        let region = region ?? PixelRect(x: 0, y: 0, width: texture.width, height: texture.height)
        guard region.width > 0, region.height > 0 else { return }
        guard region.x >= 0, region.y >= 0, region.maxX <= texture.width, region.maxY <= texture.height,
            rowBytes >= region.width * texture.format.bytesPerPixel, bytes.count >= rowBytes * (region.height - 1) + region.width * texture.format.bytesPerPixel
        else { throw GPUError.invalid("writing \(region) into a texture of \(texture.width) × \(texture.height)") }
        GPU.observeResources?(.upload(bytes.count))
        GPU.trace?("GPU: writing \(region.width)×\(region.height) into \(texture.format) texture, \(bytes.count) bytes")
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
        GPU.observeResources?(.upload(values.count * 4))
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
        GPU.observeResources?(.upload(bytes.count))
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
        try lock.withLock {
            let started = DispatchTime.now().uptimeNanoseconds
            GPU.trace?("GPU: running \(label.isEmpty ? "work" : label), \(commands.operations.count) steps")
            defer { GPU.trace?("GPU: ran \(label.isEmpty ? "work" : label) in \((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) ms") }
            if let profile = GPU.profile {
                try profiled(commands, label: label, profile)
            } else {
                let readbacks = try checked(label.isEmpty ? "running work" : label) {
                    try encodeAndSubmit(commands, label: label)
                }
                try finish(readbacks)
            }
            for pending in commands.developments {
                pending.owner.keep(pending.item, generation: pending.generation)
            }
        }
    }

    /// `run`'s work a step at a time, timing each (`profile`). Called holding `lock`.
    private func profiled(_ commands: Commands, label: String, _ profile: (String) -> Void) throws {
        var totals: [String: (ns: UInt64, count: Int)] = [:]
        let started = DispatchTime.now().uptimeNanoseconds
        for operation in commands.operations {
            var one = Commands()
            one.operations = [operation]
            let name: String, size: String
            switch operation {
            case .dispatch(let kernel, let groups, _): (name, size) = (kernel.label, "\(groups.0)×\(groups.1)×\(groups.2) groups")
            case .draw(let kernel, let targets, _): (name, size) = (kernel.label, "drawn \(targets.first?.width ?? 0)×\(targets.first?.height ?? 0)")
            case .copy(let source, let region, _, _, _): (name, size) = ("copy", "\(region.width)×\(region.height) \(source.format)")
            case .read(let texture, let readback, _): (name, size) = ("read back", "\(readback.region.width)×\(readback.region.height) \(texture.format)")
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let readbacks = try checked(label.isEmpty ? "running work" : label) { try encodeAndSubmit(one, label: label) }
            try finish(readbacks)
            let spent = DispatchTime.now().uptimeNanoseconds - start
            if GPU.profileSteps { profile("GPU step: \(String(format: "%6.2f", Double(spent) / 1e6)) ms  \(name)  \(size)") }
            totals[name, default: (0, 0)].ns += spent
            totals[name, default: (0, 0)].count += 1
        }
        let all = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        profile("GPU profile: \(label.isEmpty ? "work" : label), \(commands.operations.count) steps one at a time in \(all) ms")
        for (name, total) in totals.sorted(by: { $0.value.ns > $1.value.ns }) {
            profile("GPU profile:   \(String(format: "%7.1f", Double(total.ns) / 1e6)) ms  \(total.count)×  \(name)")
        }
    }

    /// Monotonic time for cache expiry.
    static func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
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
