// out = epilogue(A · Bᵀ + bias) in plain 32-bit arithmetic, for any graphics processor. A workgroup
// of 256 invocations (16 × 16) makes a TM × TN tile from tiles of A and B staged 16 deep, each
// invocation TM / 16 × TN / 16 of it: groups of four rows (and of four columns) 64 apart, so that
// neighbouring invocations read neighbouring vectors.
//
// TM, TN: 64 or 128. Big tiles read A and B fewer times over (what bounds a phone's matmuls as much
// as its arithmetic); 64 wide for the thin matmuls of the necks.
//! include "gemm_common"

const TM: u32 = {{TM}}u;
const TN: u32 = {{TN}}u;
const RM: u32 = TM / 64u; // groups of four rows an invocation
const RN: u32 = TN / 64u; // and of four columns
const DEPTH: u32 = 16u;

// A's tile as columns (k, then m) and B's as columns (k, then n), in vectors of four.
var<workgroup> tileA: array<vec4<f32>, TM * DEPTH / 4u>;
var<workgroup> tileB: array<vec4<f32>, TN * DEPTH / 4u>;

@compute @workgroup_size(256)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let tilesM = (p.m + TM - 1u) / TM;
    let tiles = tilesM * ((p.n + TN - 1u) / TN);
    let tx = local % 16u; // this invocation's columns: n0 + 4 tx + 64 j ..
    let ty = local / 16u; // and rows: m0 + 4 ty + 64 i ..
    for (var tile = group.x; tile < tiles; tile += groups.x) {
        let m0 = (tile % tilesM) * TM;
        let n0 = (tile / tilesM) * TN;
        // acc[4 (RN i + j) + r]: row 4 ty + 64 i + r, columns 4 tx + 64 j ..
        var acc: array<vec4<f32>, 4u * RM * RN>;
        for (var i = 0u; i < 4u * RM * RN; i++) { acc[i] = vec4<f32>(0.0); }
        for (var k0 = 0u; k0 < p.k; k0 += DEPTH) {
            // A: TM rows × 16 deep, as whole vectors (four rows at one depth): TM / 64 an invocation.
            // (Invocations writing parts of one vector race on Metal.)
            for (var i = 0u; i < TM / 64u; i++) {
                let index = local + 256u * i;
                let row = 4u * (index / DEPTH);
                let kk = index % DEPTH;
                tileA[(kk * TM + row) / 4u] = vec4<f32>(
                    vec4<f32>(loadA(m0 + row, k0 + kk), loadA(m0 + row + 1u, k0 + kk), loadA(m0 + row + 2u, k0 + kk), loadA(m0 + row + 3u, k0 + kk)));
            }
            // B: TN rows × 16 deep, as whole vectors: four rows × eight deep (a word of 4-bit B each)
            // an invocation.
            if (local < TN / 2u) {
                let row = 4u * (local / 2u);
                let part = local % 2u;
                let r0 = loadB8(n0 + row, k0 + part * 8u);
                let r1 = loadB8(n0 + row + 1u, k0 + part * 8u);
                let r2 = loadB8(n0 + row + 2u, k0 + part * 8u);
                let r3 = loadB8(n0 + row + 3u, k0 + part * 8u);
                for (var j = 0u; j < 8u; j++) {
                    tileB[((part * 8u + j) * TN + row) / 4u] = vec4<f32>(vec4<f32>(r0[j], r1[j], r2[j], r3[j]));
                }
            }
            workgroupBarrier();
            for (var kk = 0u; kk < DEPTH; kk++) {
                var bv: array<vec4<f32>, RN>;
                for (var j = 0u; j < RN; j++) { bv[j] = tileB[(kk * TN + 64u * j) / 4u + tx]; }
                for (var i = 0u; i < RM; i++) {
                    let av = tileA[(kk * TM + 64u * i) / 4u + ty];
                    for (var j = 0u; j < RN; j++) {
                        let at = 4u * (RN * i + j);
                        acc[at] = fma(vec4<f32>(av.x), bv[j], acc[at]);
                        acc[at + 1u] = fma(vec4<f32>(av.y), bv[j], acc[at + 1u]);
                        acc[at + 2u] = fma(vec4<f32>(av.z), bv[j], acc[at + 2u]);
                        acc[at + 3u] = fma(vec4<f32>(av.w), bv[j], acc[at + 3u]);
                    }
                }
            }
            workgroupBarrier();
        }
        for (var i = 0u; i < RM; i++) {
            for (var j = 0u; j < RN; j++) {
                for (var r = 0u; r < 4u; r++) {
                    let value = acc[4u * (RN * i + j) + r];
                    let m = m0 + 4u * ty + 64u * i + r;
                    let n = n0 + 4u * tx + 64u * j;
                    finish(m, n, value.x);
                    finish(m, n + 1u, value.y);
                    finish(m, n + 2u, value.z);
                    finish(m, n + 3u, value.w);
                }
            }
        }
    }
}
