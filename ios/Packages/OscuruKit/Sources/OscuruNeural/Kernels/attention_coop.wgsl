// attention.wgsl's sums with cooperative matrices (Metal's simdgroup matrices), in 32-bit floats:
// a workgroup of four subgroups of 32 takes 32 queries of one head in one window, each subgroup 8
// of them, and walks the keys 32 at a time. Per block of keys, scores = Q · Kᵀ (8 × 32 a subgroup),
// a running softmax in plain arithmetic (each invocation one row's quarter), then the block's
// share P · V (8 × 64) added to the running output, rescaled. Only for subgroups of 32 and windows
// of a multiple of 32 tokens (SAM 3's are 24 × 24, or the whole grid of 24 k × 24 k).
//
// Operand roles follow gemm_coop.wgsl's ORDER: the multiply's two operands are a tile kept as rows
// (Q, P) and one kept as columns (Kᵀ, V), and {{QK}} / {{PV}} put them in the order the device's
// translation agrees with (checked once against attention.wgsl).
//
// Workgroups loop over the (query block, head, window) items, so that the one-invocation clearing
// of workgroup memory wgpu's Metal translation adds is paid once per workgroup.
enable wgpu_cooperative_matrix;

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

// Kᵀ as 64 rows of 32 keys, V as 32 rows of 64, then each subgroup's 512 floats of scratch (its
// queries as [8][64]; then its scores [8][32] and probabilities [8][32]; then its block's output
// [8][64]), then a row of zeros to start sums from.
var<workgroup> tiles: array<f32, 6208>;
const KT_AT: u32 = 0u;
const V_AT: u32 = 2048u;
const SCRATCH_AT: u32 = 4096u;
const ZERO_AT: u32 = 6144u;

alias Rows = coop_mat8x8<f32, {{ROWS_ROLE}}>;
alias Columns = coop_mat8x8<f32, {{COLUMNS_ROLE}}>;
alias Sum = coop_mat8x8<f32, C>;

// The token at position `index` of window `w`.
fn token(w: u32, index: u32) -> u32 {
    let across = p.grid / p.window;
    let wy = w / across;
    let wx = w % across;
    return (wy * p.window + index / p.window) * p.grid + wx * p.window + index % p.window;
}

@compute @workgroup_size(128)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let count = p.window * p.window;
    let blocks = count / 32u;
    let across = p.grid / p.window;
    let items = blocks * 16u * across * across;
    let subgroup = local / 32u;
    let lane = local % 32u;
    let scratch = SCRATCH_AT + subgroup * 512u;
    let row = lane / 4u;     // this invocation's query within its subgroup's 8
    let quarter = lane % 4u; // and its quarter of that query's keys (8 of 32) and output (16 of 64)
    if (local < 64u) { tiles[ZERO_AT + local] = 0.0; }
    for (var item = group.x; item < items; item += groups.x) {
        let block = item % blocks;
        let head = (item / blocks) % 16u;
        let w = item / (blocks * 16u);
        let query = block * 32u + subgroup * 8u + row;
        let t = token(w, query);
        workgroupBarrier();
        // This subgroup's 8 queries, rotated and scaled: each invocation 8 pairs of one.
        for (var j = 0u; j < 8u; j++) {
            let i = quarter * 8u + j;
            let c = rope[query * 64u + i];
            let s = rope[query * 64u + 32u + i];
            let x0 = qkv[t * 3072u + head * 64u + 2u * i];
            let x1 = qkv[t * 3072u + head * 64u + 2u * i + 1u];
            tiles[scratch + row * 64u + 2u * i] = (x0 * c - x1 * s) * p.scale;
            tiles[scratch + row * 64u + 2u * i + 1u] = (x1 * c + x0 * s) * p.scale;
        }
        workgroupBarrier();
        var q: array<Rows, 8>;
        for (var d = 0u; d < 8u; d++) { q[d] = coopLoadT<Rows>(&tiles[scratch + 8u * d], 64u); }
        var o: array<f32, 16>;
        for (var i = 0u; i < 16u; i++) { o[i] = 0.0; }
        var top = -3.0e38;
        var total = 0.0;
        for (var k0 = 0u; k0 < count; k0 += 32u) {
            workgroupBarrier();
            // 32 keys × 32 pairs, rotated as they are loaded, and their values: 8 pairs an invocation.
            for (var j = 0u; j < 8u; j++) {
                let slot = local + 128u * j;
                let kk = slot / 32u;
                let i = slot % 32u;
                let key = k0 + kk;
                let tk = token(w, key);
                let c = rope[key * 64u + i];
                let s = rope[key * 64u + 32u + i];
                let x0 = qkv[tk * 3072u + 1024u + head * 64u + 2u * i];
                let x1 = qkv[tk * 3072u + 1024u + head * 64u + 2u * i + 1u];
                tiles[KT_AT + (2u * i) * 32u + kk] = x0 * c - x1 * s;
                tiles[KT_AT + (2u * i + 1u) * 32u + kk] = x1 * c + x0 * s;
                tiles[V_AT + kk * 64u + 2u * i] = qkv[tk * 3072u + 2048u + head * 64u + 2u * i];
                tiles[V_AT + kk * 64u + 2u * i + 1u] = qkv[tk * 3072u + 2048u + head * 64u + 2u * i + 1u];
            }
            workgroupBarrier();
            // Scores: 8 queries × 32 keys, as four 8 × 8 sums over the 64 dimensions.
            for (var j = 0u; j < 4u; j++) {
                var score = coopLoadT<Sum>(&tiles[ZERO_AT], 8u);
                for (var d = 0u; d < 8u; d++) {
                    let k = coopLoadT<Columns>(&tiles[KT_AT + 8u * d * 32u + 8u * j], 32u);
                    score = coopMultiplyAdd({{QK}}, score);
                }
                coopStoreT(score, &tiles[scratch + 8u * j], 32u);
            }
            workgroupBarrier();
            // The running softmax: each invocation reads its query's 32 scores and writes its 8
            // probabilities.
            var best = top;
            for (var k = 0u; k < 32u; k++) { best = max(best, tiles[scratch + row * 32u + k]); }
            var sum = 0.0;
            for (var k = 0u; k < 32u; k++) {
                let e = exp(tiles[scratch + row * 32u + k] - best);
                sum += e;
                if (k / 8u == quarter) { tiles[scratch + 256u + row * 32u + k] = e; }
            }
            let rescale = exp(top - best);
            total = total * rescale + sum;
            top = best;
            for (var i = 0u; i < 16u; i++) { o[i] *= rescale; }
            workgroupBarrier();
            // This block's share of the output: 8 queries × 64, summed over its 32 keys.
            var share: array<Sum, 8>;
            for (var d = 0u; d < 8u; d++) { share[d] = coopLoadT<Sum>(&tiles[ZERO_AT], 8u); }
            for (var kk = 0u; kk < 4u; kk++) {
                let probabilities = coopLoadT<Rows>(&tiles[scratch + 256u + 8u * kk], 32u);
                for (var d = 0u; d < 8u; d++) {
                    let v = coopLoadT<Columns>(&tiles[V_AT + 8u * kk * 64u + 8u * d], 64u);
                    share[d] = coopMultiplyAdd({{PV}}, share[d]);
                }
            }
            workgroupBarrier();
            for (var d = 0u; d < 8u; d++) { coopStoreT(share[d], &tiles[scratch + 8u * d], 64u); }
            workgroupBarrier();
            for (var i = 0u; i < 16u; i++) { o[i] += tiles[scratch + row * 64u + quarter * 16u + i]; }
        }
        let inverse = 1.0 / total;
        for (var i = 0u; i < 16u; i++) { out[t * 1024u + head * 64u + quarter * 16u + i] = o[i] * inverse; }
    }
}
