// out = epilogue(A · Bᵀ + bias) with cooperative matrices (Metal's simdgroup matrices): four
// subgroups of 32 each make a 32 × 32 quarter of a 64 × 64 tile as 4 × 4 matrices of 8 × 8, in
// 32-bit floats, from tiles of A and B staged 32 deep in workgroup memory. Only for subgroups of 32
// (Apple's graphics processors). wgpu's MSL backend has given no mixed-precision (half-float
// operands, float sums) version, so this stays in floats.
//
// ORDER: which staged tile is the multiply's left operand. 0: A's (A · B), 1: B's, swapped round
// (B · A), for a translation that keeps its matrices transposed; the app tries both once on the
// device against gemm.wgsl and keeps the one that agrees.
enable wgpu_cooperative_matrix;
//! include "gemm_common"

const ORDER: u32 = {{ORDER}}u;
const TILE: u32 = 64u;
const DEPTH: u32 = 32u;

// A's tile as rows of 32 (m, then k), B's as rows of 64 (k, then n); the same memory then holds the
// finished tile as rows of 64 for the epilogue. Then eight rows of zeros (stride 8) to start sums from.
var<workgroup> tiles: array<f32, 4160>;
const B_AT: u32 = 2048u;
const ZERO_AT: u32 = 4096u;

alias Left = coop_mat8x8<f32, A>;
alias Right = coop_mat8x8<f32, B>;
alias Sum = coop_mat8x8<f32, C>;

@compute @workgroup_size(128)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let tilesM = (p.m + TILE - 1u) / TILE;
    let tiles_ = tilesM * ((p.n + TILE - 1u) / TILE);
    let subgroup = local / 32u;
    let rows = (subgroup / 2u) * 32u; // this subgroup's quarter of the tile
    let columns = (subgroup % 2u) * 32u;
    if (local < 64u) { tiles[ZERO_AT + local] = 0.0; }
    for (var tile = group.x; tile < tiles_; tile += groups.x) {
        let m0 = (tile % tilesM) * TILE;
        let n0 = (tile / tilesM) * TILE;
        workgroupBarrier();
        var acc: array<Sum, 16>;
        for (var i = 0u; i < 16u; i++) { acc[i] = coopLoadT<Sum>(&tiles[ZERO_AT], 8u); }
        for (var k0 = 0u; k0 < p.k; k0 += DEPTH) {
            // A: 64 rows × 32 deep, sixteen values an invocation.
            for (var i = 0u; i < 16u; i++) {
                let index = local + 128u * i;
                let row = index / DEPTH;
                let kk = index % DEPTH;
                tiles[row * DEPTH + kk] = loadA(m0 + row, k0 + kk);
            }
            // B: 64 rows × 32 deep, two runs of eight an invocation.
            for (var i = 0u; i < 2u; i++) {
                let index = local + 128u * i;
                let row = index / 4u;
                let part = index % 4u;
                let values = loadB8(n0 + row, k0 + part * 8u);
                for (var j = 0u; j < 8u; j++) { tiles[B_AT + (part * 8u + j) * TILE + row] = values[j]; }
            }
            workgroupBarrier();
            for (var kk = 0u; kk < DEPTH; kk += 8u) {
                if (ORDER == 0u) {
                    var right: array<Right, 4>;
                    for (var j = 0u; j < 4u; j++) { right[j] = coopLoadT<Right>(&tiles[B_AT + kk * TILE + columns + 8u * j], TILE); }
                    for (var i = 0u; i < 4u; i++) {
                        let left = coopLoadT<Left>(&tiles[(rows + 8u * i) * DEPTH + kk], DEPTH);
                        for (var j = 0u; j < 4u; j++) { acc[i * 4u + j] = coopMultiplyAdd(left, right[j], acc[i * 4u + j]); }
                    }
                } else {
                    // The same sums with the operands' roles swapped: B's tile on the left.
                    var right: array<Left, 4>;
                    for (var j = 0u; j < 4u; j++) { right[j] = coopLoadT<Left>(&tiles[B_AT + kk * TILE + columns + 8u * j], TILE); }
                    for (var i = 0u; i < 4u; i++) {
                        let left = coopLoadT<Right>(&tiles[(rows + 8u * i) * DEPTH + kk], DEPTH);
                        for (var j = 0u; j < 4u; j++) { acc[i * 4u + j] = coopMultiplyAdd(right[j], left, acc[i * 4u + j]); }
                    }
                }
            }
            workgroupBarrier();
        }
        // The finished tile, as rows of 64, then the epilogue: 32 values an invocation.
        for (var i = 0u; i < 4u; i++) {
            for (var j = 0u; j < 4u; j++) { coopStoreT(acc[i * 4u + j], &tiles[(rows + 8u * i) * TILE + columns + 8u * j], TILE); }
        }
        workgroupBarrier();
        for (var i = 0u; i < 32u; i++) {
            let index = local + 128u * i;
            let row = index / TILE;
            let column = index % TILE;
            finish(m0 + row, n0 + column, tiles[row * TILE + column]);
        }
    }
}
