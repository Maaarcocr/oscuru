// Noise reduction: the plain à trous smoothing of all four channels at a spacing (the local levels
// the noise is read from, and the colour levels' guide). Separable, rows first, as the reference
// sums: a lattice tile's places, then each of its 20 rows' horizontal taps, then down.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

var<workgroup> places: array<vec4f, tile_places>;
// Row r's horizontal taps at the tile's column c: rows[r · 16 + c].
var<workgroup> rows: array<vec4f, 320>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        places[i] = textureLoad(source, tile_place(first, i), 0);
    }
    workgroupBarrier();
    for (var i = i32(index); i < tile_span * tile_side; i += tile_pixels) {
        let at = i / tile_side * tile_span + i % tile_side;
        var row = vec4f(0.0);
        for (var kx = 0; kx < 5; kx++) {
            row += b3(kx) * places[at + kx];
        }
        rows[i] = row;
    }
    workgroupBarrier();
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var sum = vec4f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        sum += b3(ky) * rows[(l.y + ky) * tile_side + l.x];
    }
    textureStore(output, p, sum);
}
