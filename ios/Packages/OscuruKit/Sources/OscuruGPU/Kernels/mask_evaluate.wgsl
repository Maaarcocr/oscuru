// One mask's weights over the coarse tier, for masks that grow, shrink or snap to edges there.

//! include "common"
//! include "color"
//! include "program"
//! include "mask"

struct Params {
    rect: vec4i,
    // The coarse tier's size.
    grid: vec2i,
    // The mask's word offset, the matte table's, and which measured pictures are bound (1 current, 2 original).
    mask: u32,
    mattes: u32,
    measured: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read> data: array<u32>;
@group(0) @binding(2) var<storage, read> mattes: array<f32>;
@group(0) @binding(3) var measured_current: texture_2d<f32>;
@group(0) @binding(4) var measured_original: texture_2d<f32>;
@group(0) @binding(5) var output: texture_storage_2d<r32float, write>;
// The luminance ranks of the measured pictures on the coarse tier (see "mask").
@group(0) @binding(6) var ranks: texture_2d<f32>;

@compute @workgroup_size(16, 16)
fn mask_evaluate(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let original = data[params.mask + 2u] == 1u;
    let measured = (params.measured & select(1u, 2u, original)) != 0u;
    var colour = vec3f(0.0);
    if (measured) {
        if (original) {
            colour = textureLoad(measured_original, texel, 0).rgb;
        } else {
            colour = textureLoad(measured_current, texel, 0).rgb;
        }
    }
    let p = vec2f(f32(texel.x) + 0.5, f32(texel.y) + 0.5);
    textureStore(output, texel, vec4f(mask_value(params.mask, p, vec2f(params.grid), colour, measured, params.mattes)));
}
