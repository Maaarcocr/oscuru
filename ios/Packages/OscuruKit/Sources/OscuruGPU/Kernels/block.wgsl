// ReferenceRenderer.blockAverage over a rectangle: each output pixel is the mean of the k × k
// pixels of its block, blocks at the right and bottom edges averaging the pixels they have.

//! include "common"

struct Params {
    // Output texels to work out.
    rect: vec4i,
    // Block position of output texel (0, 0).
    origin: vec2i,
    // Scale-1 position of the source texture's texel (0, 0).
    source_origin: vec2i,
    // The scale-1 image's size.
    size: vec2i,
    k: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn block_average(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let first = (params.origin + texel) * params.k;
    let last = min(first + vec2i(params.k), params.size);
    var sum = vec3f(0.0);
    for (var y = first.y; y < last.y; y++) {
        for (var x = first.x; x < last.x; x++) {
            sum += textureLoad(source, vec2i(x, y) - params.source_origin, 0).rgb;
        }
    }
    textureStore(output, texel, vec4f(sum / f32((last.x - first.x) * (last.y - first.y)), 1.0));
}
