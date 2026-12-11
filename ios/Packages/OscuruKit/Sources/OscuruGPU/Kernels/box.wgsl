// EdgeSnap.boxMean, one direction per pass: the mean over a window of 2 · radius + 1 pixels
// clipped to the picture (the two passes give the mean over the clipped square).

//! include "common"

struct Params {
    rect: vec4i,
    radius: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

fn mean(texel: vec2i, rows: bool) -> vec4f {
    let size = vec2i(textureDimensions(source));
    let along = select(texel.y, texel.x, rows);
    let extent = select(size.y, size.x, rows);
    let first = max(0, along - params.radius);
    let last = min(extent - 1, along + params.radius);
    var sum = vec4f(0.0);
    for (var j = first; j <= last; j++) {
        sum += textureLoad(source, select(vec2i(texel.x, j), vec2i(j, texel.y), rows), 0);
    }
    return sum / f32(last - first + 1);
}

@compute @workgroup_size(16, 16)
fn box_rows(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, mean(texel, true));
}

@compute @workgroup_size(16, 16)
fn box_columns(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, mean(texel, false));
}
