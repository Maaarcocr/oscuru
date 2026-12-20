// The colour's reduction on the demosaic's cells picture (NoiseReduction.DemosaicColour), last:
// the colour differences' last levels with their kept details, the cells' own coarse correction
// added (at working scale 2: a cell is a 2 × 2 block of the active area), into the whole picture's
// reduced cells (C1′, C2′), which the demosaic spreads (demosaic_colour.wgsl's `reduced`). One
// part of the cells picture at a time: `size` cells from `lattice.xy` in the part (whose first
// cell is `origin` among the whole picture's).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var colours: texture_2d<f32>;
@group(0) @binding(2) var colour_sums: texture_2d<f32>;
// The cells' coarse correction (NoiseReduction.Correction of the cells' small picture), when
// there is one (flags bit 1).
@group(0) @binding(3) var correction: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rg32float, write>;

//! raw "noise_coarse"

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let c = vec2i(id.xy);
    if (any(c >= params.size)) { return; }
    let p = params.lattice.xy + c;
    var differences = textureLoad(colours, p, 0).xy + textureLoad(colour_sums, p, 0).xy;
    let cell = params.origin + p;
    if ((params.flags & 2) != 0) { differences += coarse_at(correction, cell, 2).yz; }
    textureStore(output, cell, vec4f(differences, 0.0, 0.0));
}
