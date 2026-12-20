// Noise reduction, the coarse levels' picture (NoiseReductionPicture.halved): the B3 smoothing of
// luminance and the two colour differences, each pixel's nearest extending the edges, then the
// means of 2 × 2 blocks (the last row and column of blocks over the pixels there are). Along each
// axis a whole block's mean is one sum of six taps, (1 5 10 10 5 1) / 32 from 2 before its first
// pixel, and a block of one pixel is that pixel's smoothing; rows first, then down, as the reference sums.

struct Params {
    // The picture's size, and the half-size picture's.
    size: vec2i,
    half: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

fn weight(k: i32, whole: bool) -> f32 {
    if (whole) { return array(1.0, 5.0, 10.0, 10.0, 5.0, 1.0)[k] / 32.0; }
    return array(1.0, 4.0, 6.0, 4.0, 1.0, 0.0)[k] / 16.0;
}

// Each invocation makes 2 × 2 half-size places from the 8 × 8 pixels around them: 16 reads a place
// rather than 36.
@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let h = 2 * vec2i(id.xy);
    if (h.x >= params.half.x || h.y >= params.half.y) { return; }
    let whole = vec4<bool>(2 * h.x + 1 < params.size.x, 2 * h.x + 3 < params.size.x, 2 * h.y + 1 < params.size.y, 2 * h.y + 3 < params.size.y);
    var rows0: array<vec3f, 8>;
    var rows1: array<vec3f, 8>;
    for (var ky = 0; ky < 8; ky++) {
        let y = clamp(2 * h.y + ky - 2, 0, params.size.y - 1);
        var texels: array<vec3f, 8>;
        for (var kx = 0; kx < 8; kx++) {
            texels[kx] = textureLoad(source, vec2i(clamp(2 * h.x + kx - 2, 0, params.size.x - 1), y), 0).xyz;
        }
        var a = vec3f(0.0);
        var b = vec3f(0.0);
        for (var k = 0; k < 6; k++) {
            a += weight(k, whole.x) * texels[k];
            b += weight(k, whole.y) * texels[k + 2];
        }
        rows0[ky] = a;
        rows1[ky] = b;
    }
    var s00 = vec3f(0.0);
    var s10 = vec3f(0.0);
    var s01 = vec3f(0.0);
    var s11 = vec3f(0.0);
    for (var k = 0; k < 6; k++) {
        s00 += weight(k, whole.z) * rows0[k];
        s10 += weight(k, whole.z) * rows1[k];
        s01 += weight(k, whole.w) * rows0[k + 2];
        s11 += weight(k, whole.w) * rows1[k + 2];
    }
    textureStore(output, h, vec4f(s00, 0.0));
    if (h.x + 1 < params.half.x) { textureStore(output, h + vec2i(1, 0), vec4f(s10, 0.0)); }
    if (h.y + 1 < params.half.y) {
        textureStore(output, h + vec2i(0, 1), vec4f(s01, 0.0));
        if (h.x + 1 < params.half.x) { textureStore(output, h + vec2i(1, 1), vec4f(s11, 0.0)); }
    }
}
