// Noise reduction, first: the picture as luminance Y = (R + 2G + B) / 4 and colour differences
// R − G and B − G.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var picture: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let rgb = textureLoad(picture, p, 0).rgb;
    textureStore(output, p, vec4f((rgb.r + 2.0 * rgb.g + rgb.b) / 4.0, rgb.r - rgb.g, rgb.b - rgb.g, 0.0));
}
