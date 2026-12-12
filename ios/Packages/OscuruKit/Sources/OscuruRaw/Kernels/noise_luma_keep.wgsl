// Luminance, one level, last: each detail kept by its local gain and added to the sum, and the
// smoothed level carried on. The energies come from a lattice tile.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var level: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

var<workgroup> energies: array<f32, tile_places>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        energies[i] = textureLoad(level, tile_place(first, i), 0).y;
    }
    workgroupBarrier();
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var e = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        for (var kx = 0; kx < 5; kx++) {
            e += energies[tile_tap(l, kx, ky)];
        }
    }
    let here = textureLoad(level, p, 0);
    let current = textureLoad(state, p, 0);
    // flags: the first level, whose state holds no sum yet.
    let sum = select(current.y, 0.0, params.flags != 0);
    textureStore(output, p, vec4f(here.x, sum + (current.x - here.x) * keep(e, here.y), 0.0, 0.0));
}
