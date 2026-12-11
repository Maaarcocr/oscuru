// What every step of the demosaic (Demosaic.bayer) is given. Each works on a work area's mosaic,
// white balanced, edges mirrored about the work area's edge pixels.

struct Params {
    // The work area's size, and its origin in the active area (where the pattern's phase comes from).
    size: vec2i,
    origin: vec2i,
    pattern: vec4i,
    // The curve the interpolation works on: knee, √knee.
    curve: vec2f,
}

@group(0) @binding(0) var<uniform> params: Params;

fn mx(x: i32) -> i32 { return mirror(x, params.size.x); }
fn my(y: i32) -> i32 { return mirror(y, params.size.y); }
fn colour(p: vec2i) -> i32 { return colour_of(params.pattern, params.origin + p); }
