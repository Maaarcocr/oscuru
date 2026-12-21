// Noise reduction: the plain à trous smoothing of luminance and the two colour differences (the local levels
// the noise is read from, and the colour levels' guide). Separable, rows first, as the reference
// sums: each row's five taps at the spacing, then the five rows.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

//! raw "noise_means"

fn mean_source(q: vec2i) -> vec3f { return textureLoad(source, q, 0).xyz; }

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    textureStore(output, p, vec4f(local_mean(p), 0.0));
}

// Only where lattice 1's places are on the picture (every second pixel and the last,
// `params.lattice.xy` places), each written at its place: all the first lattice's local level
// reads of it when nothing else reads the smoothing at every pixel (the finest level's guide on
// lattices), a quarter of the work.
@compute @workgroup_size(16, 16)
fn places(@builtin(global_invocation_id) id: vec3u) {
    let l = vec2i(id.xy);
    if (any(l >= params.lattice.xy)) { return; }
    textureStore(output, l, vec4f(local_mean(every_second(l, params.size)), 0.0));
}
