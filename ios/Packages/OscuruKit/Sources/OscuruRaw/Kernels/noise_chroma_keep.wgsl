// Colour, one level, last: both details kept by their shared gain and added to the sums, the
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
    let s = textureLoad(state, p, 0);
    // On the first level the two differences are in the start, with no details kept yet.
    let current = select(s, vec4f(s.yz, 0.0, 0.0), params.flags != 0);
    let next = vec2f(here.x, here.z);
    textureStore(output, p, vec4f(next, current.zw + (current.xy - next) * keep(e, here.y)));
}
