// Noise reduction: the plain à trous smoothing of luminance and the two colour differences (the local levels
// the noise is read from, and the colour levels' guide). Separable, rows first, as the reference
// sums: a lattice tile's places, then each of its 20 rows' horizontal taps, then down.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

var<workgroup> places: array<vec4f, tile_places>;
//! raw "noise_means"

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        places[i] = textureLoad(source, tile_place(first, i), 0);
    }
    let m = local_mean(index);
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    textureStore(output, p, vec4f(m, 0.0));
}

fn mean_source(q: vec2i) -> vec3f { return textureLoad(source, q, 0).xyz; }

@compute @workgroup_size(16, 16)
fn direct(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u) {
    let p = direct_pixel(group, lid);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    textureStore(output, p, vec4f(local_mean_direct(p), 0.0));
}
