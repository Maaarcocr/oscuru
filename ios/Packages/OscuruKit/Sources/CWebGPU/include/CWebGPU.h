// The WebGPU C API (webgpu.h, the standard header Dawn and wgpu-native implement) and wgpu-native's
// additions (wgpu.h), as `CWebGPU` for Swift. The headers are wgpu-native 29.0.1.1's own; the
// library is fetched by scripts/fetch-webgpu.sh. webgpu.h: BSD-3-Clause, WebGPU-Native developers.
// wgpu.h: MIT or Apache-2.0, the wgpu-native authors.
#ifndef CWEBGPU_H
#define CWEBGPU_H

#include <dlfcn.h>
#include <stdbool.h>
#include "webgpu.h"
#include "wgpu.h"

// The specification's defaults for the descriptors Swift fills in, from the header's own
// initializers (which are macros, and so not visible to Swift).
static inline WGPUTextureDescriptor CWebGPUTextureDescriptor(void) { return WGPU_TEXTURE_DESCRIPTOR_INIT; }
static inline WGPUTextureViewDescriptor CWebGPUTextureViewDescriptor(void) { return WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT; }
static inline WGPUSamplerDescriptor CWebGPUSamplerDescriptor(void) { return WGPU_SAMPLER_DESCRIPTOR_INIT; }
static inline WGPUBindGroupEntry CWebGPUBindGroupEntry(void) { return WGPU_BIND_GROUP_ENTRY_INIT; }
static inline WGPUComputePassDescriptor CWebGPUComputePassDescriptor(void) { return WGPU_COMPUTE_PASS_DESCRIPTOR_INIT; }
static inline WGPURenderPipelineDescriptor CWebGPURenderPipelineDescriptor(void) { return WGPU_RENDER_PIPELINE_DESCRIPTOR_INIT; }
static inline WGPUFragmentState CWebGPUFragmentState(void) { return WGPU_FRAGMENT_STATE_INIT; }
static inline WGPUColorTargetState CWebGPUColorTargetState(void) { return WGPU_COLOR_TARGET_STATE_INIT; }
static inline WGPURenderPassDescriptor CWebGPURenderPassDescriptor(void) { return WGPU_RENDER_PASS_DESCRIPTOR_INIT; }
static inline WGPURenderPassColorAttachment CWebGPURenderPassColorAttachment(void) { return WGPU_RENDER_PASS_COLOR_ATTACHMENT_INIT; }
static inline WGPUTexelCopyTextureInfo CWebGPUTexelCopyTextureInfo(void) { return WGPU_TEXEL_COPY_TEXTURE_INFO_INIT; }
static inline WGPUTexelCopyBufferInfo CWebGPUTexelCopyBufferInfo(void) { return WGPU_TEXEL_COPY_BUFFER_INFO_INIT; }
static inline WGPUTexelCopyBufferLayout CWebGPUTexelCopyBufferLayout(void) { return WGPU_TEXEL_COPY_BUFFER_LAYOUT_INIT; }
static inline WGPULimits CWebGPULimits(void) { return WGPU_LIMITS_INIT; }
static inline WGPUDeviceDescriptor CWebGPUDeviceDescriptor(void) { return WGPU_DEVICE_DESCRIPTOR_INIT; }
static inline WGPURequestAdapterOptions CWebGPURequestAdapterOptions(void) { return WGPU_REQUEST_ADAPTER_OPTIONS_INIT; }
static inline WGPUExtent3D CWebGPUExtent3D(uint32_t width, uint32_t height, uint32_t depth) {
    WGPUExtent3D extent = WGPU_EXTENT_3D_INIT;
    extent.width = width;
    extent.height = height;
    extent.depthOrArrayLayers = depth;
    return extent;
}
/// "Not given" for a string view's length: the string ends at its first zero.
static inline size_t CWebGPUStrlen(void) { return WGPU_STRLEN; }
static inline uint64_t CWebGPUWholeSize(void) { return WGPU_WHOLE_SIZE; }

// Pipeline caches: compiled pipelines kept between launches. Only Oscuru's own wgpu-native build
// for Android has them (scripts/wgpu-native/pipeline-cache.patch), so they're found while running,
// and the official builds elsewhere link as before; without them each call does nothing.
typedef void *CWebGPUPipelineCache;
static inline void *CWebGPUSymbol(const char *name) {
    void *found = dlsym(RTLD_DEFAULT, name);
    if (found) return found;
    void *library = dlopen("libwgpu_native.so", RTLD_NOW | RTLD_NOLOAD);
    return library ? dlsym(library, name) : NULL;
}
static inline bool CWebGPUHasPipelineCaches(void) {
    return CWebGPUSymbol("wgpuDeviceCreatePipelineCache") && CWebGPUSymbol("wgpuDeviceSetPipelineCache")
        && CWebGPUSymbol("wgpuPipelineCacheGetData") && CWebGPUSymbol("wgpuPipelineCacheRelease");
}
/// A cache holding `data` (from CWebGPUPipelineCacheData on this adapter and driver; other data gives an
/// empty cache), used by every pipeline the device makes from now on.
static inline CWebGPUPipelineCache CWebGPUUsePipelineCache(WGPUDevice device, const void *data, size_t size) {
    CWebGPUPipelineCache (*create)(WGPUDevice, const void *, size_t) = (CWebGPUPipelineCache (*)(WGPUDevice, const void *, size_t))CWebGPUSymbol("wgpuDeviceCreatePipelineCache");
    void (*set)(WGPUDevice, CWebGPUPipelineCache) = (void (*)(WGPUDevice, CWebGPUPipelineCache))CWebGPUSymbol("wgpuDeviceSetPipelineCache");
    if (!create || !set) return NULL;
    CWebGPUPipelineCache cache = create(device, data, size);
    if (cache) set(device, cache);
    return cache;
}
/// The cache's data's size; copies it into `data` when `capacity` holds it.
static inline size_t CWebGPUPipelineCacheData(CWebGPUPipelineCache cache, void *data, size_t capacity) {
    size_t (*get)(CWebGPUPipelineCache, void *, size_t) = (size_t (*)(CWebGPUPipelineCache, void *, size_t))CWebGPUSymbol("wgpuPipelineCacheGetData");
    return get && cache ? get(cache, data, capacity) : 0;
}
static inline void CWebGPUPipelineCacheRelease(CWebGPUPipelineCache cache) {
    void (*release)(CWebGPUPipelineCache) = (void (*)(CWebGPUPipelineCache))CWebGPUSymbol("wgpuPipelineCacheRelease");
    if (release && cache) release(cache);
}

#endif
