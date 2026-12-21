// Noise reduction, the coarse levels' picture (NoiseReductionPicture.small): the last B3 smoothing
// of the pyramid (noise_halve), each pixel's nearest extending the edges, rows first, then down, as
// the reference sums, for one part of the whole picture's blocks.

struct Params {
    // Where the part's pyramid starts among the whole picture's blocks, and its size.
    origin: vec2i,
    area: vec2i,
    // The first block written, and how many across and down.
    first: vec2i,
    count: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
// The part's pyramid at the blocks' size.
@group(0) @binding(1) var level: texture_2d<f32>;
// The whole picture's blocks.
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

fn b3(k: i32) -> f32 { return array(1.0, 4.0, 6.0, 4.0, 1.0)[k] / 16.0; }

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let b = vec2i(id.xy);
    if (b.x >= params.count.x || b.y >= params.count.y) { return; }
    let block = params.first + b;
    let q = block - params.origin;
    var sum = vec3f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let y = clamp(q.y + ky - 2, 0, params.area.y - 1);
        var row = vec3f(0.0);
        for (var kx = 0; kx < 5; kx++) {
            row += b3(kx) * textureLoad(level, vec2i(clamp(q.x + kx - 2, 0, params.area.x - 1), y), 0).xyz;
        }
        sum += b3(ky) * row;
    }
    textureStore(output, block, vec4f(sum, 0.0));
}
