// Colour, a level on its lattice (NoiseReductionPicture.reduceChroma, j ≥ 1): the colour
// differences and the guide before on the lattice's places (every second place of the picture or
// lattice before, and the last), the edge-avoiding step of both differences among them (taps one
// place apart), weighted down by the guide's difference and the colours' own, and the details'
// shared energy, the noise from the level's local level on the same places.

//! raw "raw"
//! raw "noise_params"

// The differences before: the picture's colour state (xy, flags 1) or the lattice before's pair (zw).
@group(0) @binding(1) var state: texture_2d<f32>;
// The guide before (x): the picture's first local level, or the lattice before's local level.
@group(0) @binding(2) var guides: texture_2d<f32>;
// The level's local level on this lattice.
@group(0) @binding(3) var means: texture_2d<f32>;
// The differences before and after this level at each place.
@group(0) @binding(4) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(5) var energy_out: texture_storage_2d<r32float, write>;
// The guide at each place.
@group(0) @binding(6) var guide_out: texture_storage_2d<r32float, write>;

// A place's guide (x) and colour differences (y, z).
fn place(q: vec2i) -> vec3f {
    let at = every_second(q, params.lattice.xy);
    let v = textureLoad(state, at, 0);
    let differences = select(v.zw, v.xy, (params.flags & 1) != 0);
    return vec3f(textureLoad(guides, at, 0).x, differences);
}

fn tap(q: vec2i, centre: vec3f, k: vec3f, spatial: f32) -> vec3f {
    let c = place(q);
    let d = centre - c;
    let exponents = k * d * d;
    let w = spatial * exp(exponents.x + exponents.y + exponents.z);
    return vec3f(w * c.yz, w);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let m = textureLoad(means, p, 0).xyz;
    let s = variance(m);
    let sy = params.range / max(dot(params.a.xyz, s), 1e-20);
    let sa = params.colour_range / max(dot(params.b.xyz, s), 1e-20);
    let sb = params.colour_range / max(dot(params.c.xyz, s), 1e-20);
    let c0 = place(p);
    let k = vec3f(sy, sa, sb);
    var sum = vec3f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let row = b3(ky);
        sum += tap(direct_at(p, 0, ky), c0, k, row * b3(0));
        sum += tap(direct_at(p, 1, ky), c0, k, row * b3(1));
        sum += tap(direct_at(p, 2, ky), c0, k, row * b3(2));
        sum += tap(direct_at(p, 3, ky), c0, k, row * b3(3));
        sum += tap(direct_at(p, 4, ky), c0, k, row * b3(4));
    }
    let next = sum.xy / sum.z;
    let detail = c0.yz - next;
    let noise = max(s.x, max(s.y, s.z));
    let signal = max(m.x, 0.0);
    let factor = 1.0 + noise / max(signal * signal + noise, 1e-20);
    let va = max(dot(params.d.xyz, s), 1e-20) * factor;
    let vb = max(dot(params.e.xyz, s), 1e-20) * factor;
    let z = (detail.x * detail.x / va + detail.y * detail.y / vb) / 2.0;
    textureStore(output, p, vec4f(c0.yz, next));
    textureStore(energy_out, p, vec4f(min(z, 60000.0), 0.0, 0.0, 0.0));
    textureStore(guide_out, p, vec4f(c0.x, 0.0, 0.0, 0.0));
}
