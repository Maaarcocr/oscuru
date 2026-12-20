// The colour's fine levels on a work area's cells picture (NoiseReduction.DemosaicColour.reduced),
// last: the colour differences' last levels with their kept details, C1′ and C2′, which the
// demosaic spreads (demosaic_colour.wgsl's `reduced`). The colour's coarse levels are added at
// the end, with the luminance's (noise_end.wgsl).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var colours: texture_2d<f32>;
@group(0) @binding(2) var colour_sums: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rg32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (any(p >= params.size)) { return; }
    textureStore(output, p, vec4f(textureLoad(colours, p, 0).xy + textureLoad(colour_sums, p, 0).xy, 0.0, 0.0));
}
