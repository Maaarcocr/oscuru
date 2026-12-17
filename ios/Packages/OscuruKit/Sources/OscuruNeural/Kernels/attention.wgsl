// SAM 3's image attention: 16 heads of 64, with 2D rotary position embeddings, over windows of the
// patch grid (or the whole grid). One invocation per query, keys staged 32 at a time and taken one at
// a time with a running softmax, everything in 32-bit floats, in vectors of four.
//
// The query and the running sum are 16 named vectors each, written out in full: Metal's compiler
// keeps per-invocation arrays it can't index at compile time in slow memory.
//
// `qkv` holds each token's queries, keys and values (3 × 1024 floats, head h at 64 h); `rope` each
// position's cosines then sines for the 32 pairs of dimensions (positions counted within a window);
// the result goes to `out`, 1024 floats a token.
struct Params {
    grid: u32,   // the patch grid's side (48)
    window: u32, // the window's side (24, or the grid's for global attention)
    scale: f32,  // 1 / sqrt(64)
    pad: u32,
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> qkv: array<f32>;
@group(0) @binding(2) var<storage, read> rope: array<f32>;
@group(0) @binding(3) var<storage, read_write> out: array<f32>;

const KEYS: u32 = 32u;
var<workgroup> keys: array<vec4<f32>, 512>; // [KEYS][16]
var<workgroup> values: array<vec4<f32>, 512>;

// The token at position `index` of window `w`.
fn token(w: u32, index: u32) -> u32 {
    let across = p.grid / p.window;
    let wy = w / across;
    let wx = w % across;
    return (wy * p.window + index / p.window) * p.grid + wx * p.window + index % p.window;
}

// Dimensions 4 i .. 4 i + 3 (pairs 2 i and 2 i + 1) of `x` (at `at` in `qkv`), rotated for `position`.
fn rotated(at: u32, position: u32, i: u32) -> vec4<f32> {
    let c = vec2<f32>(rope[position * 64u + 2u * i], rope[position * 64u + 2u * i + 1u]);
    let s = vec2<f32>(rope[position * 64u + 32u + 2u * i], rope[position * 64u + 32u + 2u * i + 1u]);
    let x = vec4<f32>(qkv[at], qkv[at + 1u], qkv[at + 2u], qkv[at + 3u]);
    return vec4<f32>(x.x * c.x - x.y * s.x, x.y * c.x + x.x * s.x, x.z * c.y - x.w * s.y, x.w * c.y + x.z * s.y);
}

fn store(at: u32, v: vec4<f32>) {
    out[at] = v.x;
    out[at + 1u] = v.y;
    out[at + 2u] = v.z;
    out[at + 3u] = v.w;
}

@compute @workgroup_size(64)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let head = group.y;
    let w = group.z;
    let count = p.window * p.window;
    let index = group.x * 64u + local;
    let live = index < count;
    let t = token(w, min(index, count - 1u));
    let at = t * 3072u + head * 64u;
    var q0 = vec4<f32>(0.0);
    var q1 = vec4<f32>(0.0);
    var q2 = vec4<f32>(0.0);
    var q3 = vec4<f32>(0.0);
    var q4 = vec4<f32>(0.0);
    var q5 = vec4<f32>(0.0);
    var q6 = vec4<f32>(0.0);
    var q7 = vec4<f32>(0.0);
    var q8 = vec4<f32>(0.0);
    var q9 = vec4<f32>(0.0);
    var q10 = vec4<f32>(0.0);
    var q11 = vec4<f32>(0.0);
    var q12 = vec4<f32>(0.0);
    var q13 = vec4<f32>(0.0);
    var q14 = vec4<f32>(0.0);
    var q15 = vec4<f32>(0.0);
    if (live) {
        q0 = rotated(at + 0u, index, 0u) * p.scale;
        q1 = rotated(at + 4u, index, 1u) * p.scale;
        q2 = rotated(at + 8u, index, 2u) * p.scale;
        q3 = rotated(at + 12u, index, 3u) * p.scale;
        q4 = rotated(at + 16u, index, 4u) * p.scale;
        q5 = rotated(at + 20u, index, 5u) * p.scale;
        q6 = rotated(at + 24u, index, 6u) * p.scale;
        q7 = rotated(at + 28u, index, 7u) * p.scale;
        q8 = rotated(at + 32u, index, 8u) * p.scale;
        q9 = rotated(at + 36u, index, 9u) * p.scale;
        q10 = rotated(at + 40u, index, 10u) * p.scale;
        q11 = rotated(at + 44u, index, 11u) * p.scale;
        q12 = rotated(at + 48u, index, 12u) * p.scale;
        q13 = rotated(at + 52u, index, 13u) * p.scale;
        q14 = rotated(at + 56u, index, 14u) * p.scale;
        q15 = rotated(at + 60u, index, 15u) * p.scale;
    }
    var a0 = vec4<f32>(0.0);
    var a1 = vec4<f32>(0.0);
    var a2 = vec4<f32>(0.0);
    var a3 = vec4<f32>(0.0);
    var a4 = vec4<f32>(0.0);
    var a5 = vec4<f32>(0.0);
    var a6 = vec4<f32>(0.0);
    var a7 = vec4<f32>(0.0);
    var a8 = vec4<f32>(0.0);
    var a9 = vec4<f32>(0.0);
    var a10 = vec4<f32>(0.0);
    var a11 = vec4<f32>(0.0);
    var a12 = vec4<f32>(0.0);
    var a13 = vec4<f32>(0.0);
    var a14 = vec4<f32>(0.0);
    var a15 = vec4<f32>(0.0);
    var top = -3.0e38;
    var sum = 0.0;
    for (var k0 = 0u; k0 < count; k0 += KEYS) {
        // 32 keys × 16 vectors, rotated as they are loaded, and their values: whole vectors, as
        // invocations writing parts of one vector race on Metal.
        for (var j = 0u; j < 8u; j++) {
            let slot = local + 64u * j;
            let kk = slot / 16u;
            let i = slot % 16u;
            let ki = k0 + kk;
            var key = vec4<f32>(0.0);
            var value = vec4<f32>(0.0);
            if (ki < count) {
                let kat = token(w, ki) * 3072u + head * 64u + 4u * i;
                key = rotated(kat + 1024u, ki, i);
                value = vec4<f32>(qkv[kat + 2048u], qkv[kat + 2049u], qkv[kat + 2050u], qkv[kat + 2051u]);
            }
            keys[slot] = key;
            values[slot] = value;
        }
        workgroupBarrier();
        let n = min(KEYS, count - k0);
        for (var kk = 0u; kk < n; kk++) {
            let base = kk * 16u;
            var d = q0 * keys[base];
            d = fma(q1, keys[base + 1u], d);
            d = fma(q2, keys[base + 2u], d);
            d = fma(q3, keys[base + 3u], d);
            d = fma(q4, keys[base + 4u], d);
            d = fma(q5, keys[base + 5u], d);
            d = fma(q6, keys[base + 6u], d);
            d = fma(q7, keys[base + 7u], d);
            d = fma(q8, keys[base + 8u], d);
            d = fma(q9, keys[base + 9u], d);
            d = fma(q10, keys[base + 10u], d);
            d = fma(q11, keys[base + 11u], d);
            d = fma(q12, keys[base + 12u], d);
            d = fma(q13, keys[base + 13u], d);
            d = fma(q14, keys[base + 14u], d);
            d = fma(q15, keys[base + 15u], d);
            let score = d.x + d.y + d.z + d.w;
            if (score > top) {
                // A new largest score: what has been summed so far shrinks to its scale.
                let shrink = exp(top - score);
                sum *= shrink;
                a0 *= shrink;
                a1 *= shrink;
                a2 *= shrink;
                a3 *= shrink;
                a4 *= shrink;
                a5 *= shrink;
                a6 *= shrink;
                a7 *= shrink;
                a8 *= shrink;
                a9 *= shrink;
                a10 *= shrink;
                a11 *= shrink;
                a12 *= shrink;
                a13 *= shrink;
                a14 *= shrink;
                a15 *= shrink;
                top = score;
            }
            let e = exp(score - top);
            sum += e;
            let ev = vec4<f32>(e);
            a0 = fma(ev, values[base + 0u], a0);
            a1 = fma(ev, values[base + 1u], a1);
            a2 = fma(ev, values[base + 2u], a2);
            a3 = fma(ev, values[base + 3u], a3);
            a4 = fma(ev, values[base + 4u], a4);
            a5 = fma(ev, values[base + 5u], a5);
            a6 = fma(ev, values[base + 6u], a6);
            a7 = fma(ev, values[base + 7u], a7);
            a8 = fma(ev, values[base + 8u], a8);
            a9 = fma(ev, values[base + 9u], a9);
            a10 = fma(ev, values[base + 10u], a10);
            a11 = fma(ev, values[base + 11u], a11);
            a12 = fma(ev, values[base + 12u], a12);
            a13 = fma(ev, values[base + 13u], a13);
            a14 = fma(ev, values[base + 14u], a14);
            a15 = fma(ev, values[base + 15u], a15);
        }
        workgroupBarrier();
    }
    if (live) {
        let inverse = 1.0 / sum;
        let o = t * 1024u + head * 64u;
        store(o + 0u, a0 * inverse);
        store(o + 4u, a1 * inverse);
        store(o + 8u, a2 * inverse);
        store(o + 12u, a3 * inverse);
        store(o + 16u, a4 * inverse);
        store(o + 20u, a5 * inverse);
        store(o + 24u, a6 * inverse);
        store(o + 28u, a7 * inverse);
        store(o + 32u, a8 * inverse);
        store(o + 36u, a9 * inverse);
        store(o + 40u, a10 * inverse);
        store(o + 44u, a11 * inverse);
        store(o + 48u, a12 * inverse);
        store(o + 52u, a13 * inverse);
        store(o + 56u, a14 * inverse);
        store(o + 60u, a15 * inverse);
    }
}
