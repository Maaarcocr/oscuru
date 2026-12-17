// SAM 3's image attention: 16 heads of 64, with 2D rotary position embeddings, over windows of the
// patch grid (or the whole grid). One invocation per query, keys taken 32 at a time with a running
// softmax, everything in 32-bit floats, in vectors of four.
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

@compute @workgroup_size(64)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let head = group.y;
    let w = group.z;
    let count = p.window * p.window;
    let index = group.x * 64u + local;
    let live = index < count;
    var q: array<vec4<f32>, 16>;
    var acc: array<vec4<f32>, 16>;
    for (var i = 0u; i < 16u; i++) {
        q[i] = vec4<f32>(0.0);
        acc[i] = vec4<f32>(0.0);
    }
    if (live) {
        let t = token(w, index);
        for (var i = 0u; i < 16u; i++) {
            // Pairs 2 i and 2 i + 1: dimensions 4 i .. 4 i + 3.
            let c = vec2<f32>(rope[index * 64u + 2u * i], rope[index * 64u + 2u * i + 1u]);
            let s = vec2<f32>(rope[index * 64u + 32u + 2u * i], rope[index * 64u + 32u + 2u * i + 1u]);
            let at = t * 3072u + head * 64u + 4u * i;
            let x = vec4<f32>(qkv[at], qkv[at + 1u], qkv[at + 2u], qkv[at + 3u]);
            q[i] = vec4<f32>(x.x * c.x - x.y * s.x, x.y * c.x + x.x * s.x, x.z * c.y - x.w * s.y, x.w * c.y + x.z * s.y) * p.scale;
        }
    }
    var top = -3.0e38;
    var sum = 0.0;
    for (var k0 = 0u; k0 < count; k0 += KEYS) {
        // 32 keys × 16 vectors (two pairs of dimensions each), rotated as they are loaded, and their
        // values: whole vectors, as invocations writing parts of one vector race on Metal.
        for (var j = 0u; j < 8u; j++) {
            let slot = local + 64u * j;
            let kk = slot / 16u;
            let i = slot % 16u; // dimensions 4 i .. 4 i + 3: pairs 2 i and 2 i + 1
            let ki = k0 + kk;
            var key = vec4<f32>(0.0);
            var value = vec4<f32>(0.0);
            if (ki < count) {
                let t = token(w, ki);
                let c = vec2<f32>(rope[ki * 64u + 2u * i], rope[ki * 64u + 2u * i + 1u]);
                let s = vec2<f32>(rope[ki * 64u + 32u + 2u * i], rope[ki * 64u + 32u + 2u * i + 1u]);
                let at = t * 3072u + head * 64u + 4u * i;
                let x = vec4<f32>(qkv[at + 1024u], qkv[at + 1025u], qkv[at + 1026u], qkv[at + 1027u]);
                key = vec4<f32>(x.x * c.x - x.y * s.x, x.y * c.x + x.x * s.x, x.z * c.y - x.w * s.y, x.w * c.y + x.z * s.y);
                value = vec4<f32>(qkv[at + 2048u], qkv[at + 2049u], qkv[at + 2050u], qkv[at + 2051u]);
            }
            keys[kk * 16u + i] = key;
            values[kk * 16u + i] = value;
        }
        workgroupBarrier();
        let n = min(KEYS, count - k0);
        var scores: array<f32, 32>;
        var best = top;
        for (var kk = 0u; kk < n; kk++) {
            var sums = vec4<f32>(0.0);
            for (var i = 0u; i < 16u; i++) { sums = fma(q[i], keys[kk * 16u + i], sums); }
            let dot = sums.x + sums.y + sums.z + sums.w;
            scores[kk] = dot;
            best = max(best, dot);
        }
        let rescale = exp(top - best);
        sum *= rescale;
        for (var i = 0u; i < 16u; i++) { acc[i] *= rescale; }
        for (var kk = 0u; kk < n; kk++) {
            let e = exp(scores[kk] - best);
            sum += e;
            for (var i = 0u; i < 16u; i++) { acc[i] = fma(vec4<f32>(e), values[kk * 16u + i], acc[i]); }
        }
        top = best;
        workgroupBarrier();
    }
    if (live) {
        let t = token(w, index);
        let inverse = 1.0 / sum;
        for (var i = 0u; i < 16u; i++) {
            let value = acc[i] * inverse;
            let at = t * 1024u + head * 64u + 4u * i;
            out[at] = value.x;
            out[at + 1u] = value.y;
            out[at + 2u] = value.z;
            out[at + 3u] = value.w;
        }
    }
}
