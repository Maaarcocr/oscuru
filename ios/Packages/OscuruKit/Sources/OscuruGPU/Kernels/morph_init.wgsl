// Level 0 of a sparse table for disc morphology: the values themselves, row by row.

//! include "common"

struct Params {
    rect: vec4i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var<storage, read_write> table: array<f32>;

@compute @workgroup_size(16, 16)
fn morph_init(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    table[texel.y * params.rect.z + texel.x] = textureLoad(source, texel, 0).x;
}
