// Noise reduction, the coarse levels done: what they take away from the small picture
// (NoiseReduction.Correction), as luminance and colour differences.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var start: texture_2d<f32>;
// The last luminance state (its level plus the details kept) when the luminance was reduced
// (flags bit 0), and the colour differences' last levels and their kept details (bit 2).
@group(0) @binding(2) var luma: texture_2d<f32>;
@group(0) @binding(3) var colours: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rgba32float, write>;
@group(0) @binding(5) var colour_sums: texture_2d<f32>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let original = textureLoad(start, p, 0);
    let l = textureLoad(luma, p, 0);
    let y = select(original.x, l.x + l.y, (params.flags & 1) != 0);
    let c = textureLoad(colours, p, 0);
    var d = vec2f(0.0);
    if ((params.flags & 4) != 0) { d = c.xy + textureLoad(colour_sums, p, 0).xy - original.yz; }
    textureStore(output, p, vec4f(y - original.x, d, 0.0));
}
