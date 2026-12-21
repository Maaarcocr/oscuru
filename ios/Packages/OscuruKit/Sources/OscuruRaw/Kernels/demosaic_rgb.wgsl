// Demosaic, step 5: red and blue everywhere (at green photosites from the four neighbours, weighted
// as green was), off the demosaic's curve back to linear light.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var green: texture_2d<f32>;
@group(0) @binding(3) var colours: texture_2d<f32>;
@group(0) @binding(4) var sums: texture_2d<f32>;
@group(0) @binding(5) var output: texture_storage_2d<rgba32float, write>;

// The work area's pixel `local` (from its corner), in linear light.
fn developed(local: vec2i) -> vec3f {
    let p = params.crop.xy + local;
    let g = textureLoad(green, p, 0).r;
    var r: f32;
    var b: f32;
    switch colour(p) {
        case 0: {
            r = forward(textureLoad(mosaic, p, 0).r, params.curve);
            b = g - textureLoad(colours, p, 0).y;
        }
        case 2: {
            r = g - textureLoad(colours, p, 0).x;
            b = forward(textureLoad(mosaic, p, 0).r, params.curve);
        }
        default: {
            let epsilon = 1e-10;
            let n = textureLoad(sums, vec2i(p.x, my(p.y - 2)), 0).y + epsilon;
            let s = textureLoad(sums, vec2i(p.x, my(p.y + 2)), 0).y + epsilon;
            let w = textureLoad(sums, vec2i(mx(p.x - 2), p.y), 0).x + epsilon;
            let e = textureLoad(sums, vec2i(mx(p.x + 2), p.y), 0).x + epsilon;
            let wn = 1.0 / (n * n);
            let ws = 1.0 / (s * s);
            let ww = 1.0 / (w * w);
            let we = 1.0 / (e * e);
            let total = wn + ws + ww + we;
            let north = textureLoad(colours, vec2i(p.x, my(p.y - 1)), 0).xy;
            let south = textureLoad(colours, vec2i(p.x, my(p.y + 1)), 0).xy;
            let west = textureLoad(colours, vec2i(mx(p.x - 1), p.y), 0).xy;
            let east = textureLoad(colours, vec2i(mx(p.x + 1), p.y), 0).xy;
            let d = (wn * north + ws * south + ww * west + we * east) / total;
            r = g - d.x;
            b = g - d.y;
        }
    }
    return vec3f(inverse(r, params.curve), inverse(g, params.curve), inverse(b, params.curve));
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (any(local >= params.crop.zw)) { return; }
    textureStore(output, local, vec4f(developed(local), 0.0));
}

// With the noise reduction's first step (noise_start.wgsl) made as the pixels are: the blocks of the
// working scale's mean as luminance and colour differences into `start`, their pixels stored when a
// later step reads them (store 1). One invocation per pixel, a workgroup 16 × 16 pixels, whole
// blocks (w is 1, 2 or 4); each block summed by one invocation from workgroup memory, row by row
// as before (the same sums). One invocation per block running through its pixels took the Pixel
// 10 Pro about 26 ms a work area at w = 4 (a 480 thumbnail) against about 3 at w = 1; this way
// about 7.
struct Blocks {
    // The working scale w, and where the work area's first block starts in its pixels (1 − w … 0);
    // whether the pixels are stored.
    blocks: vec4i,
    // The blocks, and the work area's size in pixels.
    size: vec2i,
    pixels: vec2i,
    // With the colour's reduction inside the demosaic (`reduced`): Parameters.blueDetailWeight.
    blue_detail: f32,
}

@group(0) @binding(6) var start: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(7) var<uniform> blocks: Blocks;

var<workgroup> developed_here: array<vec3f, 256>;

@compute @workgroup_size(16, 16)
fn blocked(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let w = blocks.blocks.x;
    // The workgroup's blocks (16 / w a side) and its first pixel.
    let side = 16 / w;
    let first_block = vec2i(group.xy) * side;
    let corner = blocks.blocks.yz + first_block * w;
    let local = vec2i(lid.xy);
    let q = corner + local;
    let block = first_block + local / w;
    if (w == 1) {
        // Each pixel its own block: no workgroup memory or barrier (they cost scale 1 about half
        // again on the Pixel 10 Pro).
        if (any(q >= blocks.pixels) || any(block >= blocks.size)) { return; }
        let rgb = developed(q);
        if (blocks.blocks.w != 0) { textureStore(output, q, vec4f(rgb, 0.0)); }
        var sum = vec3f(0.0);
        sum += rgb;
        let mean = sum / f32(1);
        if (all(block >= kept.first) && all(block < kept.last)) {
            textureStore(start, block + kept.at, vec4f((mean.r + 2.0 * mean.g + mean.b) / 4.0, mean.r - mean.g, mean.b - mean.g, 0.0));
        }
        return;
    }
    if (all(q >= vec2i(0)) && all(q < blocks.pixels) && all(block < blocks.size)) {
        let rgb = developed(q);
        if (blocks.blocks.w != 0) { textureStore(output, q, vec4f(rgb, 0.0)); }
        developed_here[index] = rgb;
    }
    workgroupBarrier();
    let i = i32(index);
    if (i >= side * side) { return; }
    let p = first_block + vec2i(i % side, i / side);
    if (p.x >= blocks.size.x || p.y >= blocks.size.y) { return; }
    let low = max(blocks.blocks.yz + p * w, vec2i(0));
    let high = min(blocks.blocks.yz + (p + 1) * w, blocks.pixels);
    var sum = vec3f(0.0);
    for (var y = low.y; y < high.y; y++) {
        for (var x = low.x; x < high.x; x++) {
            sum += developed_here[(y - corner.y) * 16 + x - corner.x];
        }
    }
    if (any(p < kept.first) || any(p >= kept.last)) { return; }
    let rgb = sum / f32((high.x - low.x) * (high.y - low.y));
    textureStore(start, p + kept.at, vec4f((rgb.r + 2.0 * rgb.g + rgb.b) / 4.0, rgb.r - rgb.g, rgb.b - rgb.g, 0.0));
}

// With the colour's reduction inside the demosaic (Demosaic.Colour, at working scale 1 only): red
// and blue from both sets of differences, the plain ones (`colours`) for the pixel's luminance and
// the reduced ones (`reduced_colours`, at a red or blue photosite its own too) for its colour, with
// green's weights at green photosites. In linear light, G the green made, R0 and B0 the plain
// demosaic's red and blue, R1 and B1 the reduced: c1 = R1 − G, c2 = B1 − G, the luminance
// L = (R0 + 2G + B0) / 4 less blueDetailWeight of what the reduction took from B − G, and the
// pixel (G′ + c1, G′, G′ + c2) with G′ = L − (c1 + c2) / 4.
@group(0) @binding(9) var reduced_colours: texture_2d<f32>;

fn developed_reduced(local: vec2i) -> vec3f {
    let p = params.crop.xy + local;
    let g = textureLoad(green, p, 0).r;
    var r0: f32;
    var b0: f32;
    var d: vec2f;
    switch colour(p) {
        case 0: {
            r0 = forward(textureLoad(mosaic, p, 0).r, params.curve);
            b0 = g - textureLoad(colours, p, 0).y;
            d = textureLoad(reduced_colours, p, 0).xy;
        }
        case 2: {
            r0 = g - textureLoad(colours, p, 0).x;
            b0 = forward(textureLoad(mosaic, p, 0).r, params.curve);
            d = textureLoad(reduced_colours, p, 0).xy;
        }
        default: {
            let epsilon = 1e-10;
            let n = textureLoad(sums, vec2i(p.x, my(p.y - 2)), 0).y + epsilon;
            let s = textureLoad(sums, vec2i(p.x, my(p.y + 2)), 0).y + epsilon;
            let w = textureLoad(sums, vec2i(mx(p.x - 2), p.y), 0).x + epsilon;
            let e = textureLoad(sums, vec2i(mx(p.x + 2), p.y), 0).x + epsilon;
            let wn = 1.0 / (n * n);
            let ws = 1.0 / (s * s);
            let ww = 1.0 / (w * w);
            let we = 1.0 / (e * e);
            let total = wn + ws + ww + we;
            let north = vec2i(p.x, my(p.y - 1));
            let south = vec2i(p.x, my(p.y + 1));
            let west = vec2i(mx(p.x - 1), p.y);
            let east = vec2i(mx(p.x + 1), p.y);
            let plain = (wn * textureLoad(colours, north, 0).xy + ws * textureLoad(colours, south, 0).xy + ww * textureLoad(colours, west, 0).xy
                + we * textureLoad(colours, east, 0).xy) / total;
            d = (wn * textureLoad(reduced_colours, north, 0).xy + ws * textureLoad(reduced_colours, south, 0).xy
                + ww * textureLoad(reduced_colours, west, 0).xy + we * textureLoad(reduced_colours, east, 0).xy) / total;
            r0 = g - plain.x;
            b0 = g - plain.y;
        }
    }
    let green_linear = inverse(g, params.curve);
    let red = inverse(r0, params.curve);
    let blue = inverse(b0, params.curve);
    let c1 = inverse(g - d.x, params.curve) - green_linear;
    let c2 = inverse(g - d.y, params.curve) - green_linear;
    let luminance = (red + 2.0 * green_linear + blue) / 4.0 - blocks.blue_detail * (blue - green_linear - c2);
    let kept = luminance - (c1 + c2) / 4.0;
    return vec3f(kept + c1, kept, kept + c2);
}

// Which blocks of the first state are written (`blocked` and `reduced`), and where: `start` is the
// work area's own (all of them, in place) or the whole picture's (the ones the whole picture takes from this work area,
// moved to their place in it; RawWork.recordWholeStart), so no copy follows.
struct Kept {
    first: vec2i,
    last: vec2i,
    at: vec2i,
}

@group(0) @binding(8) var<uniform> kept: Kept;

// The pixels and the noise reduction's first state at working scale 1, as `blocked` makes them
// there.
@compute @workgroup_size(16, 16)
fn reduced(@builtin(global_invocation_id) id: vec3u) {
    let b = vec2i(id.xy);
    let q = b + blocks.blocks.yz;
    if (any(q >= blocks.pixels) || any(b >= blocks.size)) { return; }
    let stored = all(b >= kept.first) && all(b < kept.last);
    if (blocks.blocks.w == 0 && !stored) { return; }
    let rgb = developed_reduced(q);
    if (blocks.blocks.w != 0) { textureStore(output, q, vec4f(rgb, 0.0)); }
    if (stored) { textureStore(start, b + kept.at, vec4f((rgb.r + 2.0 * rgb.g + rgb.b) / 4.0, rgb.r - rgb.g, rgb.b - rgb.g, 0.0)); }
}
