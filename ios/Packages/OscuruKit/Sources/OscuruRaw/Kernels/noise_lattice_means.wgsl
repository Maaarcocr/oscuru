// Noise reduction: a local level on its lattice (NoiseReductionPicture.means with lattices): the
// level before on every second of its places and the last (`params.lattice.xy` places), smoothed
// among them (B3 taps one place apart), rows first as noise_smooth sums them.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

//! raw "noise_means"

fn mean_source(q: vec2i) -> vec3f { return textureLoad(source, every_second(q, params.lattice.xy), 0).xyz; }

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    textureStore(output, p, vec4f(local_mean(p), 0.0));
}
