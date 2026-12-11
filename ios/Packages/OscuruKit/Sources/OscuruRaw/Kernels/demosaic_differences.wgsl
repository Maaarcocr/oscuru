// Demosaic, step 1: green minus the other colour of the row (dh) and of the column (dv), estimated
// at every photosite by Hamilton–Adams, on the demosaic's curve.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rg32float, write>;

fn f(x: i32, y: i32) -> f32 { return forward(textureLoad(mosaic, vec2i(x, y), 0).r, params.curve); }

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let c = f(p.x, p.y);
    let eh = 0.5 * (f(mx(p.x - 1), p.y) + f(mx(p.x + 1), p.y)) + 0.25 * (2.0 * c - f(mx(p.x - 2), p.y) - f(mx(p.x + 2), p.y));
    let ev = 0.5 * (f(p.x, my(p.y - 1)) + f(p.x, my(p.y + 1))) + 0.25 * (2.0 * c - f(p.x, my(p.y - 2)) - f(p.x, my(p.y + 2)));
    let green = colour(p) == 1;
    textureStore(output, p, vec4f(select(eh - c, c - eh, green), select(ev - c, c - ev, green), 0.0, 0.0));
}
