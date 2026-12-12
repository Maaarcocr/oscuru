// Noise reduction, first: the picture, averaged over w × w blocks at a working scale w
// (NoiseReductionPicture(blocksOf:): blocks at the active area's edges over the pixels they have),
// as luminance Y = (R + 2G + B) / 4 and colour differences R − G and B − G.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var picture: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let w = params.blocks.x;
    let low = max(params.blocks.yz + p * w, vec2i(0));
    let high = min(params.blocks.yz + (p + 1) * w, params.pixels);
    var sum = vec3f(0.0);
    for (var y = low.y; y < high.y; y++) {
        for (var x = low.x; x < high.x; x++) {
            sum += textureLoad(picture, vec2i(x, y), 0).rgb;
        }
    }
    let rgb = sum / f32((high.x - low.x) * (high.y - low.y));
    textureStore(output, p, vec4f((rgb.r + 2.0 * rgb.g + rgb.b) / 4.0, rgb.r - rgb.g, rgb.b - rgb.g, 0.0));
}
