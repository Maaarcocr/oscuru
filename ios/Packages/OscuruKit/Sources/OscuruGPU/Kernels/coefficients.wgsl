// The guided filter's a and b from the box means of (I, p, I², I · p):
// a = cov(I, p) / (var(I) + ε), b = mean(p) − a · mean(I).

//! include "common"

struct Params {
    rect: vec4i,
    epsilon: f32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var means: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn guided_coefficients(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let m = textureLoad(means, texel, 0);
    let variance = fma(-m.x, m.x, m.z);
    let covariance = fma(-m.x, m.y, m.w);
    let a = covariance / (variance + params.epsilon);
    textureStore(output, texel, vec4f(a, fma(-a, m.x, m.y), 0.0, 0.0));
}
