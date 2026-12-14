// Noise reduction, the coarse levels' correction carried from the white balance it was made at to
// another (NoiseReduction.Correction.carried): each camera colour multiplied by its ratio.

struct Params {
    size: vec2i,
    // New balance over the old, per camera colour.
    ratio: vec4f,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var made: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let v = textureLoad(made, p, 0);
    let green = v.x - (v.y + v.z) / 4.0;
    let red = (v.y + green) * params.ratio.x;
    let blue = (v.z + green) * params.ratio.z;
    let g = green * params.ratio.y;
    textureStore(output, p, vec4f((red + 2.0 * g + blue) / 4.0, red - g, blue - g, 0.0));
}
