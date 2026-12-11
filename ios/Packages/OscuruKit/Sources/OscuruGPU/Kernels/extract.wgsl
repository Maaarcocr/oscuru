// A field from a picture, pixel by pixel. Modes: 0 log₂ luminance (at least 2⁻²⁰); 1 the least and
// the greatest channel; 2 light above a threshold, max(0, Y − t) / max(0.001, 1 − t); 3 luminance;
// 4 Display P3 luma of encoded values; 5 (0, x), a mask as guided coefficients that change nothing.

//! include "common"
//! include "color"

struct Params {
    rect: vec4i,
    mode: u32,
    threshold: f32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn extract(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let c = textureLoad(source, texel, 0);
    var value: vec4f;
    switch params.mode {
        case 0u: { value = vec4f(log_luminance(c.rgb)); }
        case 1u: { value = vec4f(min(c.r, min(c.g, c.b)), max(c.r, max(c.g, c.b)), 0.0, 0.0); }
        case 2u: { value = vec4f(max(0.0, luminance(c.rgb) - params.threshold) / max(0.001, 1.0 - params.threshold)); }
        case 3u: { value = vec4f(luminance(c.rgb)); }
        case 4u: { value = vec4f(luma_p3(c.rgb)); }
        default: { value = vec4f(0.0, c.x, 0.0, 0.0); }
    }
    textureStore(output, texel, value);
}
