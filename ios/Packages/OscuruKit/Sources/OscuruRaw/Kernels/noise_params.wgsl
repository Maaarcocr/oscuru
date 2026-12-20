// What every step of the noise reduction (NoiseReduction) is given, over a work area's luminance
// and colour differences, extending the nearest pixel past the edge. The vectors a…f carry
// each step's own factors (see RawWork.recordNoise). At a working scale w (NoiseReduction.apply's
// blocks) the steps run on the work area's pixels averaged over w × w blocks, and `size` and
// `origin` count blocks.

struct Params {
    size: vec2i,
    // The work area's origin in the active area (where the pattern's phase comes from), or at a
    // working scale its first block's place among the whole picture's blocks.
    origin: vec2i,
    // Each place of the 2 × 2 pattern's Bayer site: 0 red, 1 green on a red row, 2 green on a blue
    // row, 3 blue.
    sites: vec4i,
    // The taps' spacing.
    spacing: i32,
    // A step's switches.
    flags: i32,
    // The edge-avoiding ranges: −1 / (2 range²), and for colour −1 / (4 range²).
    range: f32,
    colour_range: f32,
    // The gain's bar, (bar²)^power, its power, and how much of what it takes away goes.
    bar: f32,
    amount: f32,
    power: f32,
    // The noise: variance = scale · level + offset, per colour.
    scale: vec4f,
    offset: vec4f,
    a: vec4f,
    b: vec4f,
    c: vec4f,
    d: vec4f,
    e: vec4f,
    f: vec4f,
    // The working scale w, and where the work area's first block starts in its pixels (1 − w … 0).
    blocks: vec4i,
    // The work area's size in pixels.
    pixels: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;

fn site(p: vec2i) -> i32 {
    let q = params.origin + p;
    return params.sites[(q.y & 1) * 2 + (q.x & 1)];
}

fn variance(m: vec3f) -> vec3f { return noise_variance(m, params.scale.xyz, params.offset.xyz); }

// Lattice tiles. The 5 × 5 steps run in workgroups of 16 × 16 pixels `spacing` apart (one phase of
// the spacing's lattice: RawWork's `lattice` dispatch), so the taps of a workgroup's pixels are the
// 20 × 20 places around them on the same lattice, each loaded once into workgroup memory rather
// than 25 times from the texture. Taps beyond the edge use its nearest pixel.
const tile_side = 16;
const tile_span = 20;
const tile_places = 400;
const tile_pixels = 256;

// The first pixel of a workgroup's tile: workgroups go (spacing) phases across and down within
// each 16 · spacing square.
fn tile_first(group: vec3u) -> vec2i {
    let g = vec2i(group.xy);
    // At level j the spacing is 2^j, so the low bits select the phase.
    let phase = g & vec2i(params.spacing - 1);
    return (g - phase) * tile_side + phase;
}

// The pixel tile place i stands for.
fn tile_place(first: vec2i, i: i32) -> vec2i {
    let s = params.spacing;
    let p = first + vec2i(i % tile_span - 2, i / tile_span - 2) * s;
    return clamp(p, vec2i(0), params.size - 1);
}

// Tap (kx, ky) of the workgroup's pixel l among the tile's places.
fn tile_tap(l: vec2i, kx: i32, ky: i32) -> i32 { return (l.y + ky) * tile_span + l.x + kx; }

// What a level's detail keeps (NoiseReductionPicture.gain), given its energy summed over the 5 × 5
// taps at the spacing (`sum`) and its own (`centre`): the centre counts half, e = (sum − centre / 2)
// / 24.5; s = e − 1, kept as sᵖ / (sᵖ + bar²ᵖ), and `amount` of what that takes away goes.
fn keep(sum: f32, centre: f32) -> f32 {
    let e = (sum - 0.5 * centre) / 24.5;
    let s = max(e - 1.0, 0.0);
    let sp = select(pow(s, params.power), s, params.power == 1.0 || s == 0.0);
    return 1.0 - params.amount + params.amount * sp / (sp + params.bar);
}

// The same taps read straight from the textures (each kernel's `direct` entry): pixel p's tap
// (kx, ky), the place tile_tap(l, kx, ky) stands for.
fn direct_at(p: vec2i, kx: i32, ky: i32) -> vec2i {
    return clamp(p + vec2i(kx - 2, ky - 2) * params.spacing, vec2i(0), params.size - 1);
}

// A direct entry's pixel: workgroups of 16 × 16 neighbouring pixels (not the tiles' lattice), so
// that at any spacing the invocations of a workgroup read neighbouring texels for each tap.
fn direct_pixel(group: vec3u, lid: vec3u) -> vec2i {
    return vec2i(group.xy) * tile_side + vec2i(lid.xy);
}
