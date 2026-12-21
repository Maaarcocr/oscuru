// Noise reduction, a level on its lattice: the share of its detail the gain keeps at each place,
// from the detail's energy over the 5 × 5 places around it (NoiseReductionPicture.keep of a
// detail of one).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var energies: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<r32float, write>;

//! raw "noise_keep"

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    textureStore(output, p, vec4f(keep(energy(p), textureLoad(energies, p, 0).x), 0.0, 0.0, 0.0));
}
