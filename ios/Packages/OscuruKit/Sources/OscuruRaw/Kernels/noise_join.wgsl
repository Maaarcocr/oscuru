// The coarse levels' correction of a Bayer picture whose colour was reduced inside its demosaic:
// the luminance's from the demosaiced picture's small picture, the colour's from the cells'
// (NoiseReduction.demosaiced).

struct Params {
    size: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var luma: texture_2d<f32>;
@group(0) @binding(2) var colour: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (any(p >= params.size)) { return; }
    textureStore(output, p, vec4f(textureLoad(luma, p, 0).x, textureLoad(colour, p, 0).yz, 0.0));
}
