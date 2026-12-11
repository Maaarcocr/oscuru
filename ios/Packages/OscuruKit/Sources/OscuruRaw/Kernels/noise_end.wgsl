// Noise reduction, last: back to red, green and blue from the denoised luminance and colour
// differences.

//! raw "raw"
//! raw "noise_params"

// The luminance: the last luminance state (its level plus the details kept) when the luminance was
// reduced (flags ≠ 0), else the start (its first channel).
@group(0) @binding(1) var luma: texture_2d<f32>;
@group(0) @binding(2) var colours: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let l = textureLoad(luma, p, 0);
    let y = select(l.x, l.x + l.y, params.flags != 0);
    // The colour differences' last levels and their kept details (zero when colour is not reduced).
    let c = textureLoad(colours, p, 0);
    let differences = c.xy + c.zw;
    let g = y - (differences.x + differences.y) / 4.0;
    textureStore(output, p, vec4f(differences.x + g, g, differences.y + g, 0.0));
}
