// A decoded raster, in file order and in extended linear sRGB.
//! include "common"

struct Params {
    rect: vec4i,
    origin: vec2i,
    size: vec2i,
    stored_origin: vec2i,
    step_x: vec2i,
    step_y: vec2i,
    numerator: vec2i,
    denominator: vec2i,
    colour: mat3x3f,
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

fn pixel(at: vec2i) -> vec4f {
    return textureLoad(source, p.stored_origin + at.x * p.step_x + at.y * p.step_y, 0);
}

// Measure each tap's overlap in integer units. Even if the preview dimensions
// were rounded by the decoder, adjacent tiles agree on every edge.
fn block(at: vec2i) -> vec4f {
    if (all(p.numerator == p.denominator)) { return pixel(at); }
    let a = at * p.numerator;
    let b = min(a + p.numerator, p.size * p.denominator);
    let first = a / p.denominator;
    let last = (b - vec2i(1)) / p.denominator;
    var sum = vec4f(0.0);
    for (var y = first.y; y <= last.y; y++) {
        let v = y * p.denominator.y;
        let dy = min(b.y, v + p.denominator.y) - max(a.y, v);
        for (var x = first.x; x <= last.x; x++) {
            let u = x * p.denominator.x;
            let dx = min(b.x, u + p.denominator.x) - max(a.x, u);
            sum += pixel(vec2i(x, y)) * (f32(dx) * f32(dy));
        }
    }
    return sum;
}

@compute @workgroup_size(16, 16)
fn develop(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, p.rect)) { return; }
    let value = block(p.origin + vec2i(id.xy));
    // The alpha sum is also the covered area. The renderer works on opaque colours.
    let rgb = value.rgb / max(value.a, 1e-8);
    textureStore(output, rect_pixel(id.xy, p.rect), vec4f(p.colour * rgb, 1.0));
}
