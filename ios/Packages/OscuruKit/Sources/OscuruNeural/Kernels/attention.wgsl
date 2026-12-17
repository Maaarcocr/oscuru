// SAM 3's image attention: 16 heads of 64, with 2D rotary position embeddings, over windows of the
// patch grid (or the whole grid). One invocation per query, keys taken 32 at a time with a running
// softmax, everything in 32-bit floats.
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
var<workgroup> keys: array<f32, 2048>;   // [KEYS][64]
var<workgroup> values: array<f32, 2048>;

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
    var q: array<f32, 64>;
    var acc: array<f32, 64>;
    if (live) {
        let t = token(w, index);
        for (var i = 0u; i < 32u; i++) {
            let c = rope[index * 64u + i];
            let s = rope[index * 64u + 32u + i];
            let x0 = qkv[t * 3072u + head * 64u + 2u * i];
            let x1 = qkv[t * 3072u + head * 64u + 2u * i + 1u];
            q[2u * i] = (x0 * c - x1 * s) * p.scale;
            q[2u * i + 1u] = (x1 * c + x0 * s) * p.scale;
        }
    }
    for (var i = 0u; i < 64u; i++) { acc[i] = 0.0; }
    var top = -3.0e38;
    var sum = 0.0;
    for (var k0 = 0u; k0 < count; k0 += KEYS) {
        // 32 keys × 32 pairs, rotated as they are loaded; and their values.
        for (var j = 0u; j < 16u; j++) {
            let slot = local + 64u * j; // 0 ..< 1024: key slot / 32, pair slot % 32
            let kk = slot / 32u;
            let i = slot % 32u;
            let ki = k0 + kk;
            var k0v = 0.0;
            var k1v = 0.0;
            var v0 = 0.0;
            var v1 = 0.0;
            if (ki < count) {
                let t = token(w, ki);
                let c = rope[ki * 64u + i];
                let s = rope[ki * 64u + 32u + i];
                let x0 = qkv[t * 3072u + 1024u + head * 64u + 2u * i];
                let x1 = qkv[t * 3072u + 1024u + head * 64u + 2u * i + 1u];
                k0v = x0 * c - x1 * s;
                k1v = x1 * c + x0 * s;
                v0 = qkv[t * 3072u + 2048u + head * 64u + 2u * i];
                v1 = qkv[t * 3072u + 2048u + head * 64u + 2u * i + 1u];
            }
            keys[kk * 64u + 2u * i] = k0v;
            keys[kk * 64u + 2u * i + 1u] = k1v;
            values[kk * 64u + 2u * i] = v0;
            values[kk * 64u + 2u * i + 1u] = v1;
        }
        workgroupBarrier();
        let n = min(KEYS, count - k0);
        var scores: array<f32, 32>;
        var best = top;
        for (var kk = 0u; kk < n; kk++) {
            var dot = 0.0;
            for (var i = 0u; i < 64u; i++) { dot = fma(q[i], keys[kk * 64u + i], dot); }
            scores[kk] = dot;
            best = max(best, dot);
        }
        let rescale = exp(top - best);
        sum *= rescale;
        for (var i = 0u; i < 64u; i++) { acc[i] *= rescale; }
        for (var kk = 0u; kk < n; kk++) {
            let e = exp(scores[kk] - best);
            sum += e;
            for (var i = 0u; i < 64u; i++) { acc[i] = fma(e, values[kk * 64u + i], acc[i]); }
        }
        top = best;
        workgroupBarrier();
    }
    if (live) {
        let t = token(w, index);
        let inverse = 1.0 / sum;
        for (var i = 0u; i < 64u; i++) { out[t * 1024u + head * 64u + i] = acc[i] * inverse; }
    }
}
