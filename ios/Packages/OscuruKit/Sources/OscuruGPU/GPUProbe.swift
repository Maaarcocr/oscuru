import CWebGPU
import Foundation

/// Finds which part of a kernel a graphics driver refuses to compile: each variant is compiled on a
/// device of its own (a refusal can take the device with it), and the answer says whether it
/// compiled. For bringing up a phone whose driver gives no reason (the Pixel 10 Pro's PowerVR).
public enum GPUProbe {
    /// A kernel of the library as it would be compiled, `edit` applied to its source.
    public struct Variant: Sendable {
        public var name: String
        public var checked: Bool
        public var edit: @Sendable (String) -> String

        public init(name: String, checked: Bool = true, edit: @escaping @Sendable (String) -> String = { $0 }) {
            self.name = name
            self.checked = checked
            self.edit = edit
        }
    }

    /// Compiles `file`'s `entry` once per variant and tells each outcome to `log`.
    public static func run(file: String, entry: String, constants: [String: String], variants: [Variant], log: (String) -> Void) {
        let source: String
        do {
            source = try KernelLibrary.resolveIncludes(try KernelLibrary.substitute(try KernelLibrary.source(file), constants))
        } catch {
            return log("GPU probe: \(file) could not be read: \(error)")
        }
        for variant in variants {
            let started = DispatchTime.now().uptimeNanoseconds
            let outcome: String
            do {
                let gpu = try GPU.open()
                outcome = gpu.probe(variant.edit(source), entry: entry, label: "\(file).\(entry) \(variant.name)", checked: variant.checked) ?? "compiled"
            } catch {
                outcome = "no device: \(error)"
            }
            log("GPU probe: \(file).\(entry) \(variant.name): \(outcome) in \((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000) ms")
        }
    }
}

extension GPU {
    /// Compiles `source` without keeping it; nil when it compiled, else what went wrong.
    fileprivate func probe(_ source: String, entry: String, label: String, checked: Bool) -> String? {
        do {
            try lock.withLock {
                try self.checked("compiling \(label)") {
                    let module: WGPUShaderModule? = withStringView(source) { code in
                        var wgsl = WGPUShaderSourceWGSL()
                        wgsl.chain.sType = WGPUSType_ShaderSourceWGSL
                        wgsl.code = code
                        return withUnsafeMutablePointer(to: &wgsl) { chained in
                            withStringView(label) { name in
                                var descriptor = WGPUShaderModuleDescriptor()
                                descriptor.nextInChain = UnsafeMutableRawPointer(chained).assumingMemoryBound(to: WGPUChainedStruct.self)
                                descriptor.label = name
                                return checked
                                    ? wgpuDeviceCreateShaderModule(device, &descriptor)
                                    : wgpuDeviceCreateShaderModuleTrusted(device, &descriptor, WGPUShaderRuntimeChecks_None)
                            }
                        }
                    }
                    guard let module else { throw GPUError.invalid("no shader module") }
                    defer { wgpuShaderModuleRelease(module) }
                    let pipeline: WGPUComputePipeline? = withStringView(entry) { entryPoint in
                        withStringView(label) { name in
                            var descriptor = WGPUComputePipelineDescriptor()
                            descriptor.label = name
                            descriptor.compute.module = module
                            descriptor.compute.entryPoint = entryPoint
                            return wgpuDeviceCreateComputePipeline(device, &descriptor)
                        }
                    }
                    guard let pipeline else { throw GPUError.invalid("no pipeline") }
                    wgpuComputePipelineRelease(pipeline)
                }
            }
            return nil
        } catch {
            return "\(error)".replacingOccurrences(of: "\n", with: " ")
        }
    }
}
