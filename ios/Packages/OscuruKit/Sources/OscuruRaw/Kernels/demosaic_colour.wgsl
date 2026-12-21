// Demosaic, step 4: green minus red and green minus blue at the red and blue photosites: known at
// a colour's own photosites, and at the other colour's from its four diagonal neighbours.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var green: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rg32float, write>;

fn known(x: i32, y: i32) -> f32 {
    let p = vec2i(x, y);
    return textureLoad(green, p, 0).r - forward(textureLoad(mosaic, p, 0).r, params.curve);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let c = colour(p);
    if (c == 1) {
        textureStore(output, p, vec4f(0.0));
        return;
    }
    let ym = my(p.y - 1);
    let yp = my(p.y + 1);
    let xm = mx(p.x - 1);
    let xp = mx(p.x + 1);
    let own = known(p.x, p.y);
    let other = 0.25 * (known(xm, ym) + known(xp, ym) + known(xm, yp) + known(xp, yp));
    textureStore(output, p, vec4f(select(other, own, c == 0), select(other, own, c == 2), 0.0, 0.0));
}

// With the colour's reduction inside the demosaic (Demosaic.Colour): also the reduced differences
// (green minus red and green minus blue from the reduced cells, `reduced`), the same way: at a red
// photosite green less the red its cell's reduced C1′ gives with the green made there,
// g − forward(inverse(g) + C1′), on the curve; at a blue one from its four diagonal red neighbours;
// and blue's likewise. In the margin past the sensor's edge each photosite takes the reduced
// difference of the photosite the picture is continued with there (Demosaic.site), not one from
// the margin's own green.
struct Cells {
    // The active area's size, and the first of the work area's reduced cells (among the whole
    // picture's cells).
    area: vec2i,
    first: vec2i,
}

// The work area's reduced cells, C1′ and C2′: the colour differences' last levels and their kept
// details (the colour's fine levels on the cells picture, NoiseReduction.DemosaicColour.reduced),
// summed here as they are read.
@group(0) @binding(4) var cell_levels: texture_2d<f32>;
@group(0) @binding(5) var cell_sums: texture_2d<f32>;
@group(0) @binding(6) var reduced_output: texture_storage_2d<rg32float, write>;
@group(0) @binding(7) var<uniform> sizes: Cells;

// Demosaic.site: i continued past the edges of 0 ..< n by the last pair on each side.
fn continued(i: i32, n: i32) -> i32 {
    let last = n - 1;
    return min(max(i, i & 1), last - ((i ^ last) & 1));
}

// The reduced difference of the work area's red or blue photosite p (`blue` false or true).
fn reduced_known(x: i32, y: i32, blue: bool) -> f32 {
    let a = params.origin + vec2i(x, y);
    let s = vec2i(continued(a.x, sizes.area.x), continued(a.y, sizes.area.y));
    let g = textureLoad(green, s - params.origin, 0).r;
    let at = (s >> vec2u(1u)) - sizes.first;
    let cell = textureLoad(cell_levels, at, 0).xy + textureLoad(cell_sums, at, 0).xy;
    return g - forward(inverse(g, params.curve) + select(cell.x, cell.y, blue), params.curve);
}

@compute @workgroup_size(16, 16)
fn reduced(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let c = colour(p);
    if (c == 1) {
        textureStore(output, p, vec4f(0.0));
        textureStore(reduced_output, p, vec4f(0.0));
        return;
    }
    let ym = my(p.y - 1);
    let yp = my(p.y + 1);
    let xm = mx(p.x - 1);
    let xp = mx(p.x + 1);
    let own = known(p.x, p.y);
    let other = 0.25 * (known(xm, ym) + known(xp, ym) + known(xm, yp) + known(xp, yp));
    textureStore(output, p, vec4f(select(other, own, c == 0), select(other, own, c == 2), 0.0, 0.0));
    // The other colour's diagonal neighbours.
    let blue = c == 2;
    let mine = reduced_known(p.x, p.y, blue);
    let theirs = 0.25 * (reduced_known(xm, ym, !blue) + reduced_known(xp, ym, !blue) + reduced_known(xm, yp, !blue) + reduced_known(xp, yp, !blue));
    textureStore(reduced_output, p, vec4f(select(theirs, mine, c == 0), select(theirs, mine, c == 2), 0.0, 0.0));
}
