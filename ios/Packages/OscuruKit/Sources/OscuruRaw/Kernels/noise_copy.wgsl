// Noise reduction: a rectangle of the reduction's first state (luminance and colour differences)
// copied between the whole picture's and a work area's (RawWork.wholeStart).

struct Params {
    count: vec2i,
    source_at: vec2i,
    target_at: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.count.x || p.y >= params.count.y) { return; }
    textureStore(output, params.target_at + p, textureLoad(source, params.source_at + p, 0));
}
