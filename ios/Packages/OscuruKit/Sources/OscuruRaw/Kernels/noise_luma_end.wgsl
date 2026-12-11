// Luminance done: the colour levels' start, (denoised Y, R − G, B − G) for their local levels and
// guide, and the colour differences with sums at zero.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var start: texture_2d<f32>;
@group(0) @binding(2) var state: texture_2d<f32>;
@group(0) @binding(3) var chain: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var colours: texture_storage_2d<{{FORMAT2}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let original = textureLoad(start, p, 0);
    let luma = textureLoad(state, p, 0);
    // flags: whether the luminance was reduced (else the state is unused).
    let y = select(original.x, luma.x + luma.y, params.flags != 0);
    textureStore(chain, p, vec4f(y, original.y, original.z, 0.0));
    textureStore(colours, p, vec4f(original.y, original.z, 0.0, 0.0));
}
