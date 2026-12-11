// The guided filter's terms, before their box means: guide I, values p, I², I · p.

//! include "common"

struct Params {
    rect: vec4i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var guide: texture_2d<f32>;
@group(0) @binding(2) var values: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn guided_terms(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let i = textureLoad(guide, texel, 0).x;
    let p = textureLoad(values, texel, 0).x;
    textureStore(output, texel, vec4f(i, p, i * i, i * p));
}
