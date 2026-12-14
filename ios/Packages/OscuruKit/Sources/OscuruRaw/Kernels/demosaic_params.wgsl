// What every step of the demosaic (Demosaic.bayer) is given. Each works on a work area's mosaic,
// white balanced and extended at the sensor edges. Mirroring at scratch
// bounds only affects values outside the retained part of the picture.

struct Params {
    // The work area's size, and its origin in the active area (where the pattern's phase comes from).
    size: vec2i,
    origin: vec2i,
    pattern: vec4i,
    // The curve the interpolation works on: knee, √knee.
    curve: vec2f,
    // At red and blue sites: green interpolation weights, then the balanced
    // shot-noise slope and read-noise variance for each channel.
    green_blend: vec2f,
    model: vec4f,
    // The part to write to the unpadded RGB texture.
    crop: vec4i,
}

@group(0) @binding(0) var<uniform> params: Params;

fn mx(x: i32) -> i32 { return mirror(x, params.size.x); }
fn my(y: i32) -> i32 { return mirror(y, params.size.y); }
fn colour(p: vec2i) -> i32 { return colour_of(params.pattern, params.origin + p); }
