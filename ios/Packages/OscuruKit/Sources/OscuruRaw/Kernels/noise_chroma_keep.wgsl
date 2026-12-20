// Colour, one level, last: both details kept by their shared gain and added to the sums, the
// smoothed level carried on. The differences and their sums are kept apart (two values each), so
// the next level's edge step reads only the differences.

//! raw "raw"
//! raw "noise_params"

// The differences: on the first level the start (y and z), then the last level's.
@group(0) @binding(1) var state: texture_2d<f32>;
// The edge step's smoothed differences (x and y).
@group(0) @binding(2) var level: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var energies: texture_2d<f32>;
// The details kept so far (none on the first level), and with this level's.
@group(0) @binding(5) var sums: texture_2d<f32>;
@group(0) @binding(6) var sums_out: texture_storage_2d<{{FORMAT}}, write>;

//! raw "noise_keep"

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let next = textureLoad(level, p, 0).xy;
    let e = energy(p);
    let s = textureLoad(state, p, 0);
    let first = params.flags != 0;
    let current = select(s.xy, s.yz, first);
    let kept = select(textureLoad(sums, p, 0).xy, vec2f(0.0), first);
    textureStore(output, p, vec4f(next, 0.0, 0.0));
    textureStore(sums_out, p, vec4f(kept + (current - next) * keep(e, textureLoad(energies, p, 0).x), 0.0, 0.0));
}
