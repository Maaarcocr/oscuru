// The guided filter's a and b from the box means of its terms (I, p, I², I · p):
// a = cov(I, p) / (var(I) + ε), b = mean(p) − a · mean(I); boxed along a row (box_core.wgsl's row
// kernels) as they are worked out, so they need no texture of their own. The columns are box.wgsl's.

//! include "common"

struct Params {
    rect: vec4i,
    radius: i32,
    run: i32,
    epsilon: f32,
    same_field: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var means: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

fn value_at(p: vec2i) -> vec4f {
    let terms = textureLoad(means, p, 0);
    let m = select(terms, terms.xxyy, params.same_field != 0u);
    let variance = fma(-m.x, m.x, m.z);
    let covariance = fma(-m.x, m.y, m.w);
    let a = covariance / (variance + params.epsilon);
    return vec4f(a, fma(-a, m.x, m.y), 0.0, 0.0);
}

fn picture_size() -> vec2i {
    return vec2i(textureDimensions(means));
}

//! include "box_core"
