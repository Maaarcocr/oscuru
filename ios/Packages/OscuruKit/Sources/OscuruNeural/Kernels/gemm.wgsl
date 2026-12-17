// out = epilogue(A · Bᵀ + bias) in plain 32-bit arithmetic, for any graphics processor: each of
// 256 invocations makes 4 × 4 of a 64 × 64 tile, from tiles of A and B staged 32 deep.
//! include "gemm_common"

const TILE: u32 = 64u;
const DEPTH: u32 = 32u;

// A's tile as columns (k, then m) and B's as columns (k, then n), so each invocation reads its four
// rows and its four columns side by side.
var<workgroup> tileA: array<f32, 2048>; // [DEPTH][TILE]
var<workgroup> tileB: array<f32, 2048>;

@compute @workgroup_size(256)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let tilesM = (p.m + TILE - 1u) / TILE;
    let tiles = tilesM * ((p.n + TILE - 1u) / TILE);
    let tx = local % 16u; // this invocation's columns: n0 + 4 tx ..
    let ty = local / 16u; // and rows: m0 + 4 ty ..
    // Tiles one after the other down a column of B, so a workgroup's B stays in the caches.
    for (var tile = group.x; tile < tiles; tile += groups.x) {
        let m0 = (tile % tilesM) * TILE;
        let n0 = (tile / tilesM) * TILE;
        var acc: array<vec4<f32>, 4>;
        for (var i = 0u; i < 4u; i++) { acc[i] = vec4<f32>(0.0); }
        for (var k0 = 0u; k0 < p.k; k0 += DEPTH) {
            // A: 64 rows × 32 deep, eight values an invocation.
            for (var i = 0u; i < 8u; i++) {
                let index = local + 256u * i;
                let row = index / DEPTH;
                let kk = index % DEPTH;
                tileA[kk * TILE + row] = loadA(m0 + row, k0 + kk);
            }
            // B: 64 rows × 32 deep, eight values (one word of 4-bit B) an invocation.
            let row = local / 4u;
            let part = local % 4u;
            let values = loadB8(n0 + row, k0 + part * 8u);
            for (var j = 0u; j < 8u; j++) { tileB[(part * 8u + j) * TILE + row] = values[j]; }
            workgroupBarrier();
            for (var kk = 0u; kk < DEPTH; kk++) {
                let ai = kk * TILE + ty * 4u;
                let bi = kk * TILE + tx * 4u;
                let av = vec4<f32>(tileA[ai], tileA[ai + 1u], tileA[ai + 2u], tileA[ai + 3u]);
                let bv = vec4<f32>(tileB[bi], tileB[bi + 1u], tileB[bi + 2u], tileB[bi + 3u]);
                acc[0] = fma(vec4<f32>(av.x), bv, acc[0]);
                acc[1] = fma(vec4<f32>(av.y), bv, acc[1]);
                acc[2] = fma(vec4<f32>(av.z), bv, acc[2]);
                acc[3] = fma(vec4<f32>(av.w), bv, acc[3]);
            }
            workgroupBarrier();
        }
        for (var i = 0u; i < 4u; i++) {
            for (var j = 0u; j < 4u; j++) { finish(m0 + ty * 4u + i, n0 + tx * 4u + j, acc[i][j]); }
        }
    }
}
