// Luminance, one level, last: each detail kept by its local Wiener gain and added to the sum, and
// the smoothed level carried on.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var level: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let here = textureLoad(level, p, 0);
    let e = (energy(level, p) - 0.5 * here.y) / 24.5;
    let s = max(e - 1.0, 0.0);
    let gain = s / (s + params.bar);
    let current = textureLoad(state, p, 0);
    // flags: the first level, whose state holds no sum yet.
    let sum = select(current.y, 0.0, params.flags != 0);
    textureStore(output, p, vec4f(here.x, sum + (current.x - here.x) * (1.0 - params.amount + params.amount * gain), 0.0, 0.0));
}
