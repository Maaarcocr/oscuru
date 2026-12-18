// gemm.wgsl with 16-bit arithmetic inside: A and B staged as half floats, and each 16 deep summed in
// half floats before it is added to 32-bit sums (so rounding never builds up over more than sixteen
// products). For graphics processors with `f16` (twice the arithmetic of 32-bit floats on Apple's).
// On SAM 3.1 this lands 0.1-0.4% from the model's exact maths (root mean square), where ONNX
// Runtime's 8-bit activations land 3-8% from it.
//
// Written out in full like gemm.wgsl, for the same reason.
enable f16;
//! include "gemm_common"

const TM: u32 = 128u;
const TN: u32 = 128u;
const DEPTH: u32 = 16u;

// A's tile as columns (k, then m) and B's as columns (k, then n), in vectors of four.
var<workgroup> tileA: array<vec4<f16>, 512>;
var<workgroup> tileB: array<vec4<f16>, 512>;

// Four rows of B (n, n + 1, n + 2, n + 3) at depths k .. k + 7 into the tile, as whole vectors (invocations
// writing parts of one vector race on Metal).
fn stageB(n: u32, k: u32, at: u32) {
    if (B_MODE == 0u) {
        // One word of eight 4-bit values a row, and its block's scale and zero point (zero outside B).
        var words = vec4<u32>(0u);
        var scale = vec4<f32>(0.0);
        var zero = vec4<f32>(0.0);
        if (k < p.k) {
            for (var r = 0u; r < 4u; r++) {
                if (n + r < p.n) {
                    words[r] = b[p.bOffset + (n + r) * p.blocks * 16u + k / 8u];
                    let block = (n + r) * p.blocks + k / 128u;
                    scale[r] = scales[p.sOffset + 2u * block];
                    zero[r] = scales[p.sOffset + 2u * block + 1u];
                }
            }
        }
        tileB[at + 0u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(0u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 32u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(4u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 64u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(8u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 96u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(12u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 128u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(16u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 160u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(20u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 192u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(24u)) & vec4<u32>(15u)) - zero) * scale);
        tileB[at + 224u] = vec4<f16>((vec4<f32>((words >> vec4<u32>(28u)) & vec4<u32>(15u)) - zero) * scale);
    } else {
        for (var j = 0u; j < 8u; j++) {
            var v = vec4<f32>(0.0);
            if (k + j < p.k) {
                for (var r = 0u; r < 4u; r++) {
                    if (n + r < p.n) { v[r] = bitcast<f32>(b[p.bOffset + (n + r) * p.k + k + j]); }
                }
            }
            tileB[at + 32u * j] = vec4<f16>(v);
        }
    }
}

@compute @workgroup_size(256)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(num_workgroups) groups: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let tilesM = (p.m + TM - 1u) / TM;
    let tiles = tilesM * ((p.n + TN - 1u) / TN);
    let tx = local % 16u;
    let ty = local / 16u;
    for (var tile = group.x; tile < tiles; tile += groups.x) {
        let m0 = (tile % tilesM) * TM;
        let n0 = (tile / tilesM) * TN;
        var c000 = vec4<f32>(0.0);
        var c001 = vec4<f32>(0.0);
        var c002 = vec4<f32>(0.0);
        var c003 = vec4<f32>(0.0);
        var c010 = vec4<f32>(0.0);
        var c011 = vec4<f32>(0.0);
        var c012 = vec4<f32>(0.0);
        var c013 = vec4<f32>(0.0);
        var c100 = vec4<f32>(0.0);
        var c101 = vec4<f32>(0.0);
        var c102 = vec4<f32>(0.0);
        var c103 = vec4<f32>(0.0);
        var c110 = vec4<f32>(0.0);
        var c111 = vec4<f32>(0.0);
        var c112 = vec4<f32>(0.0);
        var c113 = vec4<f32>(0.0);
        for (var k0 = 0u; k0 < p.k; k0 += DEPTH) {
            // A: 128 rows × 16 deep, as whole vectors (four rows at one depth), two an invocation.
            for (var s = 0u; s < 2u; s++) {
                let index = local + 256u * s;
                let row = 4u * (index / DEPTH);
                let kk = index % DEPTH;
                tileA[(kk * TM + row) / 4u] = vec4<f16>(vec4<f32>(
                    loadA(m0 + row, k0 + kk), loadA(m0 + row + 1u, k0 + kk), loadA(m0 + row + 2u, k0 + kk), loadA(m0 + row + 3u, k0 + kk)));
            }
            // B: 128 rows × 16 deep: four rows × eight deep an invocation, the first 64.
            if (local < 64u) {
                let row = 4u * (local / 2u);
                let part = local % 2u;
                stageB(n0 + row, k0 + 8u * part, (8u * part * TN + row) / 4u);
            }
            workgroupBarrier();
            var h000 = vec4<f16>(0.0h);
            var h001 = vec4<f16>(0.0h);
            var h002 = vec4<f16>(0.0h);
            var h003 = vec4<f16>(0.0h);
            var h010 = vec4<f16>(0.0h);
            var h011 = vec4<f16>(0.0h);
            var h012 = vec4<f16>(0.0h);
            var h013 = vec4<f16>(0.0h);
            var h100 = vec4<f16>(0.0h);
            var h101 = vec4<f16>(0.0h);
            var h102 = vec4<f16>(0.0h);
            var h103 = vec4<f16>(0.0h);
            var h110 = vec4<f16>(0.0h);
            var h111 = vec4<f16>(0.0h);
            var h112 = vec4<f16>(0.0h);
            var h113 = vec4<f16>(0.0h);
            for (var kk = 0u; kk < DEPTH; kk++) {
                let a0 = tileA[kk * 32u + ty];
                let a1 = tileA[kk * 32u + 16u + ty];
                let b0 = tileB[kk * 32u + tx];
                let b1 = tileB[kk * 32u + 16u + tx];
                h000 = fma(vec4<f16>(a0.x), b0, h000);
                h001 = fma(vec4<f16>(a0.y), b0, h001);
                h002 = fma(vec4<f16>(a0.z), b0, h002);
                h003 = fma(vec4<f16>(a0.w), b0, h003);
                h010 = fma(vec4<f16>(a0.x), b1, h010);
                h011 = fma(vec4<f16>(a0.y), b1, h011);
                h012 = fma(vec4<f16>(a0.z), b1, h012);
                h013 = fma(vec4<f16>(a0.w), b1, h013);
                h100 = fma(vec4<f16>(a1.x), b0, h100);
                h101 = fma(vec4<f16>(a1.y), b0, h101);
                h102 = fma(vec4<f16>(a1.z), b0, h102);
                h103 = fma(vec4<f16>(a1.w), b0, h103);
                h110 = fma(vec4<f16>(a1.x), b1, h110);
                h111 = fma(vec4<f16>(a1.y), b1, h111);
                h112 = fma(vec4<f16>(a1.z), b1, h112);
                h113 = fma(vec4<f16>(a1.w), b1, h113);
            }
            c000 += vec4<f32>(h000);
            c001 += vec4<f32>(h001);
            c002 += vec4<f32>(h002);
            c003 += vec4<f32>(h003);
            c010 += vec4<f32>(h010);
            c011 += vec4<f32>(h011);
            c012 += vec4<f32>(h012);
            c013 += vec4<f32>(h013);
            c100 += vec4<f32>(h100);
            c101 += vec4<f32>(h101);
            c102 += vec4<f32>(h102);
            c103 += vec4<f32>(h103);
            c110 += vec4<f32>(h110);
            c111 += vec4<f32>(h111);
            c112 += vec4<f32>(h112);
            c113 += vec4<f32>(h113);
            workgroupBarrier();
        }
        finish4(m0 + 4u * ty + 0u, n0 + 4u * tx + 0u, c000);
        finish4(m0 + 4u * ty + 1u, n0 + 4u * tx + 0u, c001);
        finish4(m0 + 4u * ty + 2u, n0 + 4u * tx + 0u, c002);
        finish4(m0 + 4u * ty + 3u, n0 + 4u * tx + 0u, c003);
        finish4(m0 + 4u * ty + 0u, n0 + 4u * tx + 64u, c010);
        finish4(m0 + 4u * ty + 1u, n0 + 4u * tx + 64u, c011);
        finish4(m0 + 4u * ty + 2u, n0 + 4u * tx + 64u, c012);
        finish4(m0 + 4u * ty + 3u, n0 + 4u * tx + 64u, c013);
        finish4(m0 + 4u * ty + 64u, n0 + 4u * tx + 0u, c100);
        finish4(m0 + 4u * ty + 65u, n0 + 4u * tx + 0u, c101);
        finish4(m0 + 4u * ty + 66u, n0 + 4u * tx + 0u, c102);
        finish4(m0 + 4u * ty + 67u, n0 + 4u * tx + 0u, c103);
        finish4(m0 + 4u * ty + 64u, n0 + 4u * tx + 64u, c110);
        finish4(m0 + 4u * ty + 65u, n0 + 4u * tx + 64u, c111);
        finish4(m0 + 4u * ty + 66u, n0 + 4u * tx + 64u, c112);
        finish4(m0 + 4u * ty + 67u, n0 + 4u * tx + 64u, c113);
    }
}
