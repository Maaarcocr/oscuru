// The coarse levels' correction of a Bayer picture whose colour was reduced inside its demosaic:
// the luminance's from the demosaiced picture's small picture, the colour's from the cells'
// (NoiseReduction.demosaiced), its R − G and B − G moved to where the cells' red and blue
// photosites are (Correction.moved), so the picture reads all three planes at one place.

struct Params {
    size: vec2i,
    // Where the cells' red and blue photosites are from their middles, in pixels at working
    // scale 1 (NoiseReduction.DemosaicColour.shifts): red's, then blue's.
    shifts: vec4f,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var luma: texture_2d<f32>;
@group(0) @binding(2) var colour: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

//! raw "noise_coarse"

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (any(p >= params.size)) { return; }
    let u = vec2f(p);
    let c1 = coarse_from(colour, u - params.shifts.xy / 4.0).y;
    let c2 = coarse_from(colour, u - params.shifts.zw / 4.0).z;
    textureStore(output, p, vec4f(textureLoad(luma, p, 0).x, c1, c2, 0.0));
}
