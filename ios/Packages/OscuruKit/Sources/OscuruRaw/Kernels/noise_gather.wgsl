// Noise reduction at a working scale: what a work area's reduction changes in the blocks its last
// step reads (each block's mean as it leaves it, less the mean it started from), into the whole
// picture's (RawWork.recordGather), where later developments carry it from.

struct Params {
    count: vec2i,
    // The first block in the work area's change, and in the whole picture's.
    source: vec2i,
    target_at: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var reduced: texture_2d<f32>;
// The blocks' means as luminance and colour differences (noise_start.wgsl).
@group(0) @binding(2) var start: texture_2d<f32>;
@group(0) @binding(3) var whole: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.count.x || p.y >= params.count.y) { return; }
    let s = textureLoad(start, params.source + p, 0).xyz;
    let g = s.x - (s.y + s.z) / 4.0;
    let before = vec3f(s.y + g, g, s.z + g);
    textureStore(whole, params.target_at + p, vec4f(textureLoad(reduced, params.source + p, 0).rgb - before, 0.0));
}
