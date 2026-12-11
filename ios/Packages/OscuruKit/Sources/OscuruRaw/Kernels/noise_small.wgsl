// Noise reduction, the coarse levels' picture (NoiseReductionPicture.small): the plain à trous
// approximation after the fine levels, averaged over 4 × 4 blocks of the active area (the last row
// and column of blocks over the pixels there are), for one part of the whole picture's blocks.

struct Params {
    // The work area's origin in the active area, and the active area's size.
    origin: vec2i,
    area: vec2i,
    // The first block written, and how many across and down.
    first: vec2i,
    count: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
// The approximation over the work area.
@group(0) @binding(1) var level: texture_2d<f32>;
// The whole picture's blocks.
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let b = vec2i(id.xy);
    if (b.x >= params.count.x || b.y >= params.count.y) { return; }
    let block = params.first + b;
    let low = block * 4;
    let high = min(low + 4, params.area);
    var sum = vec3f(0.0);
    for (var y = low.y; y < high.y; y++) {
        for (var x = low.x; x < high.x; x++) {
            sum += textureLoad(level, vec2i(x, y) - params.origin, 0).xyz;
        }
    }
    let n = f32((high.x - low.x) * (high.y - low.y));
    textureStore(output, block, vec4f(sum / n, 0.0));
}
