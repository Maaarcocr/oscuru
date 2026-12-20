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

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let h = vec2i(id.xy);
    if (h.x >= params.half.x || h.y >= params.half.y) { return; }
    let wholeX = 2 * h.x + 1 < params.size.x;
    let wholeY = 2 * h.y + 1 < params.size.y;
    var sum = vec3f(0.0);
    for (var ky = 0; ky < 6; ky++) {
        let y = clamp(2 * h.y + ky - 2, 0, params.size.y - 1);
        var row = vec3f(0.0);
        for (var kx = 0; kx < 6; kx++) {
            let x = clamp(2 * h.x + kx - 2, 0, params.size.x - 1);
            row += weight(kx, wholeX) * textureLoad(source, vec2i(x, y), 0).xyz;
        }
        sum += weight(ky, wholeY) * row;
    }
    textureStore(output, h, vec4f(sum, 0.0));
}
