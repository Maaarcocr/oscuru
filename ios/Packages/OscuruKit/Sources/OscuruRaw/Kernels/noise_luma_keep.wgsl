// Luminance, one level, last: each detail kept by its local gain and added to the sum, and the
// smoothed level carried on.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var level: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var energies: texture_2d<f32>;

//! raw "noise_keep"

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let here = textureLoad(level, p, 0);
    let e = energy(p);
    let current = textureLoad(state, p, 0);
    let sum = select(current.y, 0.0, params.flags != 0);
    var k = keep(e, here.y);
    if (params.a.x > 0.0 || params.a.w > 0.0) {
        k *= 1.0 - params.a[site(p)] * (64.0 / (64.0 + here.y));
    }
    textureStore(output, p, vec4f(here.x, sum + (current.x - here.x) * k, 0.0, 0.0));
}
