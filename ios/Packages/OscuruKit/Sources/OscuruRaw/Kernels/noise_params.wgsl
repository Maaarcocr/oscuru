// What every step of the noise reduction (NoiseReduction) is given, over a work area's luminance
// and colour differences, edges mirrored about the work area's edge pixels. The vectors a…f carry
// each step's own factors (see RawNoiseReduction.swift).

struct Params {
    size: vec2i,
    // The work area's origin in the active area (where the pattern's phase comes from).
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
    // The Wiener bar, squared, and how much of what it takes away goes.
    bar: f32,
    amount: f32,
    // The level's factors against the plain model: on the range's variance and on the detail's.
    range_factor: f32,
    detail_factor: f32,
    // The noise: variance = scale · level + offset, per colour.
    scale: vec4f,
    offset: vec4f,
    a: vec4f,
    b: vec4f,
    c: vec4f,
    d: vec4f,
    e: vec4f,
    f: vec4f,
}

@group(0) @binding(0) var<uniform> params: Params;

// `count` taps `spacing` apart around i, mirrored (NoiseReductionPicture.tapIndices).
fn tap(i: i32, k: i32, n: i32) -> i32 { return mirror(i + (k - 2) * params.spacing, n); }

fn site(p: vec2i) -> i32 {
    let q = params.origin + p;
    return params.sites[(q.y & 1) * 2 + (q.x & 1)];
}

fn variance(m: vec3f) -> vec3f { return noise_variance(m, params.scale.xyz, params.offset.xyz); }

// The Wiener energy: `z` over the 5 × 5 taps at the spacing, the centre counting half, against the
// others.
fn energy(z: texture_2d<f32>, p: vec2i) -> f32 {
    var e = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        let y = tap(p.y, ky, params.size.y);
        for (var kx = 0; kx < 5; kx++) {
            e += textureLoad(z, vec2i(tap(p.x, kx, params.size.x), y), 0).y;
        }
    }
    return e;
}
