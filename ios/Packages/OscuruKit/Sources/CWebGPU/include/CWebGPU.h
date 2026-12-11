// The WebGPU C API (webgpu.h, the standard header Dawn and wgpu-native implement) and wgpu-native's
// additions (wgpu.h), as `CWebGPU` for Swift. The headers are wgpu-native 29.0.1.1's own; the
// library is fetched by scripts/fetch-webgpu.sh. webgpu.h: BSD-3-Clause, WebGPU-Native developers.
// wgpu.h: MIT or Apache-2.0, the wgpu-native authors.
#ifndef CWEBGPU_H
#define CWEBGPU_H

#include "webgpu.h"
#include "wgpu.h"

// The specification's defaults for the descriptors Swift fills in, from the header's own
// initializers (which are macros, and so not visible to Swift).
static inline WGPUTextureDescriptor CWebGPUTextureDescriptor(void) { return WGPU_TEXTURE_DESCRIPTOR_INIT; }
static inline WGPUTextureViewDescriptor CWebGPUTextureViewDescriptor(void) { return WGPU_TEXTURE_VIEW_DESCRIPTOR_INIT; }
static inline WGPUSamplerDescriptor CWebGPUSamplerDescriptor(void) { return WGPU_SAMPLER_DESCRIPTOR_INIT; }
static inline WGPUBindGroupEntry CWebGPUBindGroupEntry(void) { return WGPU_BIND_GROUP_ENTRY_INIT; }
static inline WGPUComputePassDescriptor CWebGPUComputePassDescriptor(void) { return WGPU_COMPUTE_PASS_DESCRIPTOR_INIT; }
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

#endif
