// How much of a frame a mask covers: the sum of its weights over each 16 × 16 workgroup of the
// rectangle, one texel of `sums` per workgroup, added up after they are read back.

//! include "common"

struct Params {
    // The masks texture's texels to sum.
    rect: vec4i,
    // The mask's layer and channel (mask m: layer m / 4, channel m % 4).
    layer: i32,
    channel: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var masks: texture_2d_array<f32>;
@group(0) @binding(2) var sums: texture_storage_2d<r32float, write>;

var<workgroup> partial: array<f32, 256>;

@compute @workgroup_size(16, 16)
fn cover(
    @builtin(global_invocation_id) id: vec3u, @builtin(local_invocation_index) index: u32, @builtin(workgroup_id) group: vec3u
) {
    var weight = 0.0;
    if (in_rect(id.xy, params.rect)) {
        weight = clamp(textureLoad(masks, rect_pixel(id.xy, params.rect), params.layer, 0)[params.channel], 0.0, 1.0);
    }
    partial[index] = weight;
    workgroupBarrier();
    for (var step = 128u; step > 0u; step = step >> 1u) {
        if (index < step) {
            partial[index] += partial[index + step];
        }
        workgroupBarrier();
    }
    if (index == 0u) {
        textureStore(sums, vec2i(group.xy), vec4f(partial[0], 0.0, 0.0, 0.0));
    }
}
