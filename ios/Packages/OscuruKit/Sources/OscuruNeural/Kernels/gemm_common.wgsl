// What OscuruNeural's matmuls share: out = epilogue(A · Bᵀ + bias), A M × K (activations, read
// through one of several loaders), B N × K (weights: ONNX Runtime's 4-bit MatMulNBits blocks, or
// plain floats). gemm.wgsl works it out in plain arithmetic, gemm_coop.wgsl with cooperative
// matrices; both in 32-bit floats, a 64 × 64 tile of the output at a time, each workgroup taking
// tiles until none are left (so its workgroup memory is set up once, not once a tile).
//
// Constants substituted per variant:
//   A_MODE  0: rows of A in `a`, K floats each.
//           1: SAM's patches: A's row m is the 3 × 14 × 14 pixels of patch m (the picture in `a` as
//              three planes of SIDE × SIDE), K = 588.
//           2: a 3 × 3 convolution's inputs: the picture in `a` is H × W pixels of CI channels each
//              (rows of pixels, channels innermost); row m is pixel m's 3 × 3 neighbourhood, K = 9 CI,
//              (ky, kx, channel) order, zero outside the picture.
//   B_MODE  0: 4-bit blocks of 128 (`b` as words, eight values a word, low nibble first; `scales`
//              holds each block's scale then its zero point, as floats).
//           1: floats, N rows of K.
//   ACT     0: none, 1: GELU (erf).
//   OUT     0: out[m][n] = value (rows of N).
//           1: out[m][n] += value (the residual stream).
//           2: a 2 × 2 stride-2 transposed convolution: n = (dy · 2 + dx) · C + c, written as pixel
//              (2y + dy, 2x + dx) of a 2H × 2W picture of C channels, where m = y · W + x.
//           3: planes: out[n][m] (ONNX's channels-first layout).
//           4: out[m][n] = value + extra[pos(m)][n], SAM's position embeddings (24 × 24, tiled over
//              the patch grid; with A_MODE 1).

const A_MODE: u32 = {{A_MODE}}u;
const B_MODE: u32 = {{B_MODE}}u;
const ACT: u32 = {{ACT}}u;
const OUT: u32 = {{OUT}}u;

struct Params {
    m: u32,
    n: u32,
    k: u32,
    // A_MODE 1: the picture's side; A_MODE 2 and OUT 2: the input picture's width and height;
    // OUT 2: C.
    width: u32,
    height: u32,
    channels: u32,
    blocks: u32,     // B_MODE 0: 128-value blocks a row of B (K / 128 rounded up)
    bOffset: u32,    // where B starts in `b` (words)
    sOffset: u32,    // and its scales in `scales`
    biasOffset: u32, // and its bias in `bias`
    pad0: u32,
    pad1: u32,
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read> a: array<f32>;
@group(0) @binding(2) var<storage, read> b: array<u32>;
@group(0) @binding(3) var<storage, read> scales: array<f32>;
@group(0) @binding(4) var<storage, read> bias: array<f32>;
@group(0) @binding(5) var<storage, read_write> out: array<f32>;
@group(0) @binding(6) var<storage, read> extra: array<f32>;

// erf through Numerical Recipes' erfc (Chebyshev fit, fractional error under 1.2e-7 everywhere).
fn erf(x: f32) -> f32 {
    let z = abs(x);
    let t = 1.0 / (1.0 + 0.5 * z);
    let c = t * exp(-z * z - 1.26551223 + t * (1.00002368 + t * (0.37409196 + t * (0.09678418 + t * (-0.18628806 +
        t * (0.27886807 + t * (-1.13520398 + t * (1.48851587 + t * (-0.82215223 + t * 0.17087277)))))))));
    return select(1.0 - c, c - 1.0, x < 0.0);
}

fn gelu(x: f32) -> f32 {
    return 0.5 * x * (1.0 + erf(x * 0.7071067811865476));
}


// The epilogue for one output value: bias, activation, and where it goes.
fn finish(m: u32, n: u32, sum: f32) {
    if (m >= p.m || n >= p.n) { return; }
    var value = sum + bias[p.biasOffset + n];
    if (ACT == 1u) { value = gelu(value); }
    if (OUT == 0u) {
        out[m * p.n + n] = value;
    } else if (OUT == 1u) {
        out[m * p.n + n] += value;
    } else if (OUT == 2u) {
        let y = m / p.width;
        let x = m % p.width;
        let sub = n / p.channels;
        let c = n % p.channels;
        out[((2u * y + sub / 2u) * 2u * p.width + 2u * x + sub % 2u) * p.channels + c] = value;
    } else if (OUT == 3u) {
        out[n * p.m + m] = value;
    } else {
        let grid = p.width / 14u;
        let pos = ((m / grid) % 24u) * 24u + (m % grid) % 24u;
        out[m * p.n + n] = value + extra[pos * p.n + n];
    }
}

// B's value at row n, depth k (k a multiple of 8 for 4-bit B: eight values from one word).
fn loadB8(n: u32, k: u32) -> array<f32, 8> {
    var values = array<f32, 8>(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    if (n >= p.n || k >= p.k) { return values; }
    if (B_MODE == 0u) {
        let word = b[p.bOffset + n * p.blocks * 16u + k / 8u];
        let block = n * p.blocks + k / 128u;
        let scale = scales[p.sOffset + 2u * block];
        let zero = scales[p.sOffset + 2u * block + 1u];
        for (var j = 0u; j < 8u; j++) { values[j] = (f32((word >> (4u * j)) & 15u) - zero) * scale; }
    } else {
        for (var j = 0u; j < 8u; j++) {
            if (k + j < p.k) { values[j] = bitcast<f32>(b[p.bOffset + n * p.k + k + j]); }
        }
    }
    return values;
}

// A's value at row m, depth k, zero outside.
fn loadA(row: u32, k: u32) -> f32 {
    if (row >= p.m || k >= p.k) { return 0.0; }
    if (A_MODE == 0u) {
        return a[row * p.k + k];
    } else if (A_MODE == 1u) {
        let grid = p.width / 14u;
        let py = row / grid;
        let px = row % grid;
        let plane = k / 196u;
        let within = k % 196u;
        let y = py * 14u + within / 14u;
        let x = px * 14u + within % 14u;
        return a[(plane * p.width + y) * p.width + x];
    } else {
        let tap = k / p.channels;
        let c = k % p.channels;
        let y = i32(row / p.width) + i32(tap / 3u) - 1;
        let x = i32(row % p.width) + i32(tap % 3u) - 1;
        if (y < 0 || x < 0 || y >= i32(p.height) || x >= i32(p.width)) { return 0.0; }
        return a[(u32(y) * p.width + u32(x)) * p.channels + c];
    }
}
