// SAM 3's image attention: 16 heads of 64, with 2D rotary position embeddings, over windows of the
// patch grid (or the whole grid), in 32-bit floats. Tiled like a matmul (flash attention): a
// workgroup of 128 invocations takes 64 queries of one head in one window, and goes through the keys
// 32 at a time with a running softmax. Each invocation works out a 4 × 4 block of the scores (queries
// 4 ty + r, keys 4 tx + c) and keeps 4 × 8 of the result (queries 4 ty + r, dimensions 4 tx + c and
// 32 + 4 tx + c), so each value staged in workgroup memory is used several times over.
//
// Every value an invocation keeps is named and every loop over them written out: Metal's compiler
// puts per-invocation arrays it can't index at compile time in slow memory.
//
// `qkv` holds each token's queries, keys and values (3 × 1024 floats, head h at 64 h); `rope` each
// position's cosines then sines for the 32 pairs of dimensions (positions counted within a window);
// the result goes to `out`, 1024 floats a token. Windows hold a multiple of 64 tokens.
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
// The queries, by dimension: [64 dimensions][16 vectors of four queries]. 16 KB.
var<workgroup> queries: array<vec4<f32>, 1024>;
// The keys by dimension, [64][8 vectors of four keys]; then the softmax's numerators by key,
// [32 keys][16 vectors of four queries]. 8 KB.
var<workgroup> keysThenP: array<vec4<f32>, 512>;
// Each row's largest score in each invocation's four keys, [8][16 vectors of four queries]; then the
// values, [32 keys][16 vectors of four dimensions]. 8 KB.
var<workgroup> partsThenValues: array<vec4<f32>, 512>;

// The token at position `index` of window `w`.
fn token(w: u32, index: u32) -> u32 {
    let across = p.grid / p.window;
    let wy = w / across;
    let wx = w % across;
    return (wy * p.window + index / p.window) * p.grid + wx * p.window + index % p.window;
}

// Dimensions 4 i .. 4 i + 3 (pairs 2 i and 2 i + 1) of the vector at `at` in `qkv`, rotated for
// `position`.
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

@compute @workgroup_size(128)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let head = group.y;
    let w = group.z;
    let count = p.window * p.window;
    let q0 = group.x * 64u;
    let tx = local % 8u;
    let ty = local / 8u;
    // The queries, rotated and scaled: blocks of four queries × four dimensions, read as rows and
    // stored as columns (whole vectors), two an invocation.
    for (var s = 0u; s < 2u; s++) {
        let block = local + 128u * s;
        let qv = block % 16u;
        let i = block / 16u; // dimensions 4 i .. 4 i + 3
        let r0 = rotated(token(w, q0 + 4u * qv + 0u) * 3072u + head * 64u + 4u * i, q0 + 4u * qv + 0u, i) * p.scale;
        let r1 = rotated(token(w, q0 + 4u * qv + 1u) * 3072u + head * 64u + 4u * i, q0 + 4u * qv + 1u, i) * p.scale;
        let r2 = rotated(token(w, q0 + 4u * qv + 2u) * 3072u + head * 64u + 4u * i, q0 + 4u * qv + 2u, i) * p.scale;
        let r3 = rotated(token(w, q0 + 4u * qv + 3u) * 3072u + head * 64u + 4u * i, q0 + 4u * qv + 3u, i) * p.scale;
        queries[(4u * i + 0u) * 16u + qv] = vec4<f32>(r0.x, r1.x, r2.x, r3.x);
        queries[(4u * i + 1u) * 16u + qv] = vec4<f32>(r0.y, r1.y, r2.y, r3.y);
        queries[(4u * i + 2u) * 16u + qv] = vec4<f32>(r0.z, r1.z, r2.z, r3.z);
        queries[(4u * i + 3u) * 16u + qv] = vec4<f32>(r0.w, r1.w, r2.w, r3.w);
    }
    var top0 = -3.0e38;
    var sum0 = 0.0;
    var o0 = vec4<f32>(0.0);
    var u0 = vec4<f32>(0.0);
    var top1 = -3.0e38;
    var sum1 = 0.0;
    var o1 = vec4<f32>(0.0);
    var u1 = vec4<f32>(0.0);
    var top2 = -3.0e38;
    var sum2 = 0.0;
    var o2 = vec4<f32>(0.0);
    var u2 = vec4<f32>(0.0);
    var top3 = -3.0e38;
    var sum3 = 0.0;
    var o3 = vec4<f32>(0.0);
    var u3 = vec4<f32>(0.0);
    for (var k0 = 0u; k0 < count; k0 += KEYS) {
        workgroupBarrier();
        // The keys, rotated: blocks of four keys × four dimensions, one an invocation.
        {
            let kv = local % 8u;
            let i = local / 8u;
            let r0 = rotated(token(w, k0 + 4u * kv + 0u) * 3072u + head * 64u + 1024u + 4u * i, k0 + 4u * kv + 0u, i);
            let r1 = rotated(token(w, k0 + 4u * kv + 1u) * 3072u + head * 64u + 1024u + 4u * i, k0 + 4u * kv + 1u, i);
            let r2 = rotated(token(w, k0 + 4u * kv + 2u) * 3072u + head * 64u + 1024u + 4u * i, k0 + 4u * kv + 2u, i);
            let r3 = rotated(token(w, k0 + 4u * kv + 3u) * 3072u + head * 64u + 1024u + 4u * i, k0 + 4u * kv + 3u, i);
            keysThenP[(4u * i + 0u) * 8u + kv] = vec4<f32>(r0.x, r1.x, r2.x, r3.x);
            keysThenP[(4u * i + 1u) * 8u + kv] = vec4<f32>(r0.y, r1.y, r2.y, r3.y);
            keysThenP[(4u * i + 2u) * 8u + kv] = vec4<f32>(r0.z, r1.z, r2.z, r3.z);
            keysThenP[(4u * i + 3u) * 8u + kv] = vec4<f32>(r0.w, r1.w, r2.w, r3.w);
        }
        workgroupBarrier();
        var s0 = vec4<f32>(0.0);
        var s1 = vec4<f32>(0.0);
        var s2 = vec4<f32>(0.0);
        var s3 = vec4<f32>(0.0);
        for (var d = 0u; d < 64u; d++) {
            let a = queries[d * 16u + ty];
            let b = keysThenP[d * 8u + tx];
            s0 = fma(vec4<f32>(a.x), b, s0);
            s1 = fma(vec4<f32>(a.y), b, s1);
            s2 = fma(vec4<f32>(a.z), b, s2);
            s3 = fma(vec4<f32>(a.w), b, s3);
        }
        // Each row's largest score: this invocation's four keys, then all 32 through workgroup memory.
        partsThenValues[tx * 16u + ty] = vec4<f32>(max(max(s0.x, s0.y), max(s0.z, s0.w)), max(max(s1.x, s1.y), max(s1.z, s1.w)), max(max(s2.x, s2.y), max(s2.z, s2.w)), max(max(s3.x, s3.y), max(s3.z, s3.w)));
        workgroupBarrier();
        var best = partsThenValues[ty];
        for (var t = 1u; t < 8u; t++) { best = max(best, partsThenValues[t * 16u + ty]); }
        let new0 = max(top0, best.x);
        let shrink0 = exp(top0 - new0);
        top0 = new0;
        let e0 = exp(s0 - vec4<f32>(new0));
        sum0 = sum0 * shrink0 + e0.x + e0.y + e0.z + e0.w;
        o0 *= shrink0;
        u0 *= shrink0;
        let new1 = max(top1, best.y);
        let shrink1 = exp(top1 - new1);
        top1 = new1;
        let e1 = exp(s1 - vec4<f32>(new1));
        sum1 = sum1 * shrink1 + e1.x + e1.y + e1.z + e1.w;
        o1 *= shrink1;
        u1 *= shrink1;
        let new2 = max(top2, best.z);
        let shrink2 = exp(top2 - new2);
        top2 = new2;
        let e2 = exp(s2 - vec4<f32>(new2));
        sum2 = sum2 * shrink2 + e2.x + e2.y + e2.z + e2.w;
        o2 *= shrink2;
        u2 *= shrink2;
        let new3 = max(top3, best.w);
        let shrink3 = exp(top3 - new3);
        top3 = new3;
        let e3 = exp(s3 - vec4<f32>(new3));
        sum3 = sum3 * shrink3 + e3.x + e3.y + e3.z + e3.w;
        o3 *= shrink3;
        u3 *= shrink3;
        workgroupBarrier();
        // The numerators by key (whole vectors of four queries), and the values.
        keysThenP[(4u * tx + 0u) * 16u + ty] = vec4<f32>(e0.x, e1.x, e2.x, e3.x);
        keysThenP[(4u * tx + 1u) * 16u + ty] = vec4<f32>(e0.y, e1.y, e2.y, e3.y);
        keysThenP[(4u * tx + 2u) * 16u + ty] = vec4<f32>(e0.z, e1.z, e2.z, e3.z);
        keysThenP[(4u * tx + 3u) * 16u + ty] = vec4<f32>(e0.w, e1.w, e2.w, e3.w);
        for (var s = 0u; s < 4u; s++) {
            let slot = local + 128u * s;
            let k = slot / 16u;
            let i = slot % 16u;
            let at = token(w, k0 + k) * 3072u + head * 64u + 2048u + 4u * i;
            partsThenValues[slot] = vec4<f32>(qkv[at], qkv[at + 1u], qkv[at + 2u], qkv[at + 3u]);
        }
        workgroupBarrier();
        for (var k = 0u; k < KEYS; k++) {
            let a = keysThenP[k * 16u + ty];
            let v0 = partsThenValues[k * 16u + tx];
            let v1 = partsThenValues[k * 16u + 8u + tx];
            o0 = fma(vec4<f32>(a.x), v0, o0);
            u0 = fma(vec4<f32>(a.x), v1, u0);
            o1 = fma(vec4<f32>(a.y), v0, o1);
            u1 = fma(vec4<f32>(a.y), v1, u1);
            o2 = fma(vec4<f32>(a.z), v0, o2);
            u2 = fma(vec4<f32>(a.z), v1, u2);
            o3 = fma(vec4<f32>(a.w), v0, o3);
            u3 = fma(vec4<f32>(a.w), v1, u3);
        }
    }
    // Each row's sum: this invocation's keys, then all of them through workgroup memory.
    workgroupBarrier();
    partsThenValues[tx * 16u + ty] = vec4<f32>(sum0, sum1, sum2, sum3);
    workgroupBarrier();
    var total = vec4<f32>(0.0);
    for (var t = 0u; t < 8u; t++) { total += partsThenValues[t * 16u + ty]; }
    let inverse = 1.0 / total;
    let at0 = token(w, q0 + 4u * ty + 0u) * 1024u + head * 64u + 4u * tx;
    store(at0, o0 * inverse.x);
    store(at0 + 32u, u0 * inverse.x);
    let at1 = token(w, q0 + 4u * ty + 1u) * 1024u + head * 64u + 4u * tx;
    store(at1, o1 * inverse.y);
    store(at1 + 32u, u1 * inverse.y);
    let at2 = token(w, q0 + 4u * ty + 2u) * 1024u + head * 64u + 4u * tx;
    store(at2, o2 * inverse.z);
    store(at2 + 32u, u2 * inverse.z);
    let at3 = token(w, q0 + 4u * ty + 3u) * 1024u + head * 64u + 4u * tx;
    store(at3, o3 * inverse.w);
    store(at3 + 32u, u3 * inverse.w);
}
