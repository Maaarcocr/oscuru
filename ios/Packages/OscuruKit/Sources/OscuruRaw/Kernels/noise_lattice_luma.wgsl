// Luminance, a level on its lattice (NoiseReductionPicture.reduceLuma, j ≥ 1): the level before on
// the lattice's places (every second place of the picture or lattice before, and the last), the
// edge-avoiding step among them (taps one place apart), and the detail's energy against the noise
// the level carries, from its local level on the same places.

//! raw "raw"
//! raw "noise_params"

// The level before: the picture's luminance state (x, flags 1) or the lattice before's pair (y).
@group(0) @binding(1) var state: texture_2d<f32>;
// The level's local level on this lattice.
@group(0) @binding(2) var means: texture_2d<f32>;
// The level before and after this one at each place.
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var energy_out: texture_storage_2d<r32float, write>;

fn level(q: vec2i) -> f32 {
    let v = textureLoad(state, every_second(q, params.lattice.xy), 0);
    return select(v.y, v.x, (params.flags & 1) != 0);
}

fn tap(q: vec2i, centre: f32, k: f32, spatial: f32) -> vec2f {
    let c = level(q);
    let d = centre - c;
    let w = spatial * exp(k * d * d);
    return vec2f(w * c, w);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let s = variance(textureLoad(means, p, 0).xyz);
    let range = max(dot(params.a.xyz, s), 1e-20);
    let detail_variance = max(dot(params.b.xyz, s), 1e-20);
    let k = params.range / range;
    let c0 = level(p);
    var sum = vec2f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let row = b3(ky);
        sum += tap(direct_at(p, 0, ky), c0, k, row * b3(0));
        sum += tap(direct_at(p, 1, ky), c0, k, row * b3(1));
        sum += tap(direct_at(p, 2, ky), c0, k, row * b3(2));
        sum += tap(direct_at(p, 3, ky), c0, k, row * b3(3));
        sum += tap(direct_at(p, 4, ky), c0, k, row * b3(4));
    }
    let next = sum.x / sum.y;
    let detail = c0 - next;
    let z = detail * detail / detail_variance;
    textureStore(output, p, vec4f(c0, next, 0.0, 0.0));
    textureStore(energy_out, p, vec4f(min(z, 60000.0), 0.0, 0.0, 0.0));
}
