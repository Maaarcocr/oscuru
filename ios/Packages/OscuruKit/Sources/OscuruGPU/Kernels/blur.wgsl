// ReferenceRenderer.blur, one direction per pass: a normalized Gaussian kernel of 2 · reach + 1
// taps (from `weights`), edges clamped.

//! include "common"

struct Params {
    rect: vec4i,
    reach: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var<storage, read> weights: array<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

fn blurred(texel: vec2i, direction: vec2i) -> vec4f {
    var sum = vec4f(0.0);
    for (var k = -params.reach; k <= params.reach; k++) {
        sum += weights[k + params.reach] * load_clamped(source, texel + k * direction);
    }
    return sum;
}

@compute @workgroup_size(16, 16)
fn blur_rows(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, blurred(texel, vec2i(1, 0)));
}

@compute @workgroup_size(16, 16)
fn blur_columns(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, blurred(texel, vec2i(0, 1)));
}
