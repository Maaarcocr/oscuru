// Demosaic, between steps 3 and 4 (Demosaic.Colour): a picture of the colour differences, one
// texel per 2 × 2 cell of the mosaic (cell (i, j) holds photosites 2i…2i + 1 and 2j…2j + 1 of
// the active area), whose colour noise is reduced at half size before the demosaic fills in red
// and blue. Each cell's red photosite less the green made there, C1 = R − g1, and its blue less
// the green there, C2 = B − g2, in linear light, with the luminance (g1 + g2) / 2 + (C1 + C2) / 4
// as the reduction's guide: luminance and colour differences, as the noise reduction's states are.
// A cell whose photosites are past the sensor's edge (the last of an odd size) reads the mosaic's
// margin there, which repeats the photosites the picture is continued with.

//! raw "raw"
//! raw "demosaic_params"

struct Cells {
    // The first cell written (among the whole picture's cells) and how many across and down.
    first: vec2i,
    count: vec2i,
    // The output's first cell (among the whole picture's cells).
    at: vec2i,
    // Where the cell's red photosite and its blue one are in it.
    red: vec2i,
    blue: vec2i,
    // `kept`: the cells written into the whole picture's cells picture too, from the first to the
    // last (exclusive), among the whole picture's cells.
    kept_first: vec2i,
    kept_last: vec2i,
}

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var green: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;
@group(0) @binding(4) var<uniform> cells: Cells;

fn cell_at(cell: vec2i) -> vec4f {
    let r = 2 * cell + cells.red - params.origin;
    let b = 2 * cell + cells.blue - params.origin;
    let g1 = inverse(textureLoad(green, r, 0).r, params.curve);
    let g2 = inverse(textureLoad(green, b, 0).r, params.curve);
    let c1 = textureLoad(mosaic, r, 0).r - g1;
    let c2 = textureLoad(mosaic, b, 0).r - g2;
    return vec4f((g1 + g2) / 2.0 + (c1 + c2) / 4.0, c1, c2, 0.0);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let c = vec2i(id.xy);
    if (any(c >= cells.count)) { return; }
    let cell = cells.first + c;
    textureStore(output, cell - cells.at, cell_at(cell));
}

// The same, the cells the whole picture's cells picture takes from this work area written into it
// too (RawWork.recordWholeStart), rather than copied there after.
@group(0) @binding(5) var whole_cells: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn kept(@builtin(global_invocation_id) id: vec3u) {
    let c = vec2i(id.xy);
    if (any(c >= cells.count)) { return; }
    let cell = cells.first + c;
    let value = cell_at(cell);
    textureStore(output, cell - cells.at, value);
    if (all(cell >= cells.kept_first) && all(cell < cells.kept_last)) { textureStore(whole_cells, cell, value); }
}
