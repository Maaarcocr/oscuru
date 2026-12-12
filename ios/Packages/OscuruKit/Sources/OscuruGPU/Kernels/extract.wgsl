// A field from a picture (fields.wgsl), pixel by pixel, into a texture of its own.

//! include "common"
//! include "fields"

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
    textureStore(output, texel, field_of(params.mode, textureLoad(source, texel, 0), params.threshold));
}
