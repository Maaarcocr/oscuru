// Luminance, the levels made on lattices brought to every pixel (NoiseReductionPicture.returned),
// each in turn: from the sixteen places q around pixel p (Catmull–Rom weights s), with the level's
// own edge-avoiding weight between p's luminance so far and the level before at q,
// Σ s · exp(−d² / (2 range² v(p))) · (luminance(p) − the level after at q), the weights not made to
// sum to one, is taken from p's luminance; its gain (linearly between places) keeps that share as
// detail. v(p) is the noise the level's differences carry at its local level linearly at p.

//! raw "raw"
//! raw "noise_params"
//! raw "noise_lattice"

// The luminance after the levels made at every pixel and the detail kept (x, y).
@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;
// Each level: the level before and after at its places, its local level and its gain there. The
// first lattice has every second pixel (params.lattice.xy places), the second every fourth
// (params.lattice.zw), when there is one (flags 1).
@group(0) @binding(3) var pair1: texture_2d<f32>;
@group(0) @binding(4) var means1: texture_2d<f32>;
@group(0) @binding(5) var gains1: texture_2d<f32>;
@group(0) @binding(6) var pair2: texture_2d<f32>;
@group(0) @binding(7) var means2: texture_2d<f32>;
@group(0) @binding(8) var gains2: texture_2d<f32>;

// What the level takes from pixel p (x) and its gain there (y). `difference`: the level's
// luminance variance per unit variance of each colour.
fn taken(p: vec2i, c: f32, pair: texture_2d<f32>, means: texture_2d<f32>, gains: texture_2d<f32>, m: i32, count: vec2i, difference: vec3f) -> vec2f {
    let s = params.range / max(dot(difference, variance(between(means, p, m, count).xyz)), 1e-20);
    let k = p / m;
    let t = vec2f(p % m) / f32(m);
    let wx = around(t.x);
    let wy = around(t.y);
    var acc = 0.0;
    for (var a = 0; a < 4; a++) {
        let y = clamp(k.y - 1 + a, 0, count.y - 1);
        for (var b = 0; b < 4; b++) {
            let q = textureLoad(pair, vec2i(clamp(k.x - 1 + b, 0, count.x - 1), y), 0).xy;
            let d = c - q.x;
            acc += wy[a] * wx[b] * exp(s * d * d) * (c - q.y);
        }
    }
    return vec2f(acc, between(gains, p, m, count).x);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let here = textureLoad(state, p, 0);
    var c = here.x;
    var kept = here.y;
    let one = taken(p, c, pair1, means1, gains1, 2, params.lattice.xy, params.a.xyz);
    c -= one.x;
    kept += one.x * one.y;
    if ((params.flags & 1) != 0) {
        let two = taken(p, c, pair2, means2, gains2, 4, params.lattice.zw, params.b.xyz);
        c -= two.x;
        kept += two.x * two.y;
    }
    textureStore(output, p, vec4f(c, kept, 0.0, 0.0));
}
