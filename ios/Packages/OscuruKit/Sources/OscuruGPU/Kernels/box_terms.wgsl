// The guided filter's terms, guide I, values p, I² and I · p, boxed along a row (box_core.wgsl's
// row kernels) as they are read: guide and values each through its mode (fields.wgsl), so neither
// the fields nor the terms need a texture of their own. The columns are box.wgsl's.

//! include "common"
//! include "fields"

struct Params {
    rect: vec4i,
    radius: i32,
    run: i32,
    guide_mode: u32,
    values_mode: u32,
    same_field: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var guide: texture_2d<f32>;
@group(0) @binding(2) var values: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

fn value_at(p: vec2i) -> vec4f {
    let i = field_of(params.guide_mode, textureLoad(guide, p, 0), 0.0).x;
    if (params.same_field != 0u) { return vec4f(i, i * i, 0.0, 0.0); }
    let v = field_of(params.values_mode, textureLoad(values, p, 0), 0.0).x;
    return vec4f(i, v, i * i, i * v);
}

fn picture_size() -> vec2i {
    return vec2i(textureDimensions(values));
}

//! include "box_core"
