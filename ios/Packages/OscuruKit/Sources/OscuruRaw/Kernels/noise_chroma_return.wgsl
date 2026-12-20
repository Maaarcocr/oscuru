// Colour, the levels made on lattices brought to every pixel (NoiseReductionPicture.returnedColour),
// each in turn: as the luminance's (noise_luma_return), both differences sharing one weight from
// the guide's difference and their own. The guide at p is the level's guide before it: the
// picture's first local level at p for the first lattice, the first lattice's local level linearly
// at p for the second.

//! raw "raw"
//! raw "noise_params"
//! raw "noise_lattice"

// The colour differences after the level made at every pixel (xy), and the details kept.
@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var sums: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var sums_out: texture_storage_2d<{{FORMAT}}, write>;
// The picture's first local level (its guide is x).
@group(0) @binding(5) var guide: texture_2d<f32>;
// Each level: the differences before and after at its places, its local level, its gain and its
// guide there. The first lattice has every second pixel (params.lattice.xy places), the second
// every fourth (params.lattice.zw), when there is one (flags 1).
@group(0) @binding(6) var pair1: texture_2d<f32>;
@group(0) @binding(7) var means1: texture_2d<f32>;
@group(0) @binding(8) var gains1: texture_2d<f32>;
@group(0) @binding(9) var guides1: texture_2d<f32>;
@group(0) @binding(10) var pair2: texture_2d<f32>;
@group(0) @binding(11) var means2: texture_2d<f32>;
@group(0) @binding(12) var gains2: texture_2d<f32>;
@group(0) @binding(13) var guides2: texture_2d<f32>;

// What the level takes from both differences at pixel p (xy) and its gain there (z). The
// differences' variances per unit variance of each colour: dy (the guide's), da, db.
fn taken(
    p: vec2i, g: f32, c: vec2f, pair: texture_2d<f32>, means: texture_2d<f32>, gains: texture_2d<f32>, guides: texture_2d<f32>, m: i32, count: vec2i,
    dy: vec3f, da: vec3f, db: vec3f
) -> vec3f {
    let s = variance(between(means, p, m, count).xyz);
    let sy = params.range / max(dot(dy, s), 1e-20);
    let sa = params.colour_range / max(dot(da, s), 1e-20);
    let sb = params.colour_range / max(dot(db, s), 1e-20);
    let k = p / m;
    let t = vec2f(p % m) / f32(m);
    let wx = around(t.x);
    let wy = around(t.y);
    var acc = vec2f(0.0);
    for (var a = 0; a < 4; a++) {
        let y = clamp(k.y - 1 + a, 0, count.y - 1);
        for (var b = 0; b < 4; b++) {
            let at = vec2i(clamp(k.x - 1 + b, 0, count.x - 1), y);
            let q = textureLoad(pair, at, 0);
            let dg = g - textureLoad(guides, at, 0).x;
            let d = c - q.xy;
            acc += wy[a] * wx[b] * exp(sy * dg * dg + sa * d.x * d.x + sb * d.y * d.y) * (c - q.zw);
        }
    }
    return vec3f(acc, between(gains, p, m, count).x);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var c = textureLoad(state, p, 0).xy;
    var kept = textureLoad(sums, p, 0).xy;
    let one = taken(p, textureLoad(guide, p, 0).x, c, pair1, means1, gains1, guides1, 2, params.lattice.xy, params.a.xyz, params.b.xyz, params.c.xyz);
    c -= one.xy;
    kept += one.xy * one.z;
    if ((params.flags & 1) != 0) {
        let g = between(means1, p, 2, params.lattice.xy).x;
        let two = taken(p, g, c, pair2, means2, gains2, guides2, 4, params.lattice.zw, params.d.xyz, params.e.xyz, params.f.xyz);
        c -= two.xy;
        kept += two.xy * two.z;
    }
    textureStore(output, p, vec4f(c, 0.0, 0.0));
    textureStore(sums_out, p, vec4f(kept, 0.0, 0.0));
}
