// Luminance, one level, last: each detail kept by its local gain and added to the sum, and the
// smoothed level carried on. The energies come from a lattice tile.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var level: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

//! raw "noise_keep"

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    let l = vec2i(lid.xy);
    let here = load_level(first, l, index);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let e = energy(l);
    let current = textureLoad(state, p, 0);
    // flags: the first level, whose state holds no sum yet.
    let sum = select(current.y, 0.0, params.flags != 0);
    // Only the finest Bayer step sets a. Keep the unattenuated energy for the gain.
    var k = keep(e, here.y);
    if (params.a.x > 0.0 || params.a.w > 0.0) {
        k *= 1.0 - params.a[site(p)] * (64.0 / (64.0 + here.y));
    }
    textureStore(output, p, vec4f(here.x, sum + (current.x - here.x) * k, 0.0, 0.0));
}

@compute @workgroup_size(16, 16)
fn direct(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u) {
    let p = direct_pixel(group, lid);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let here = textureLoad(level, p, 0);
    let e = energy_direct(p);
    let current = textureLoad(state, p, 0);
    let sum = select(current.y, 0.0, params.flags != 0);
    var k = keep(e, here.y);
    if (params.a.x > 0.0 || params.a.w > 0.0) {
        k *= 1.0 - params.a[site(p)] * (64.0 / (64.0 + here.y));
    }
    textureStore(output, p, vec4f(here.x, sum + (current.x - here.x) * k, 0.0, 0.0));
}
