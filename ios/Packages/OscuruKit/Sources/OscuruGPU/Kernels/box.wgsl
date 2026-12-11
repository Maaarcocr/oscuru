// EdgeSnap.boxMean, one direction per pass: the mean over a window of 2 · radius + 1 pixels
// clipped to the picture (the two passes give the mean over the clipped square).
//
// Each invocation works along a run of `run` pixels of a row (or column), sliding the window: the
// sum over the first pixel's window, then for each next pixel the one that comes in added and the
// one that leaves taken off, so a pixel costs about two loads whatever the radius. Runs are short,
// so the sum's rounding never builds up. With runs of one pixel, each window is summed whole, in
// the same order wherever the picture starts (RenderPass.boxMean).

//! include "common"

struct Params {
    rect: vec4i,
    radius: i32,
    run: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

// The run starting at `start`, `along` pixels along `step` from the picture's edge, which is
// `extent` pixels long that way.
fn slide(start: vec2i, step: vec2i, along: i32, extent: i32) {
    let radius = params.radius;
    var sum = vec4f(0.0);
    for (var j = max(0, along - radius); j <= min(extent - 1, along + radius); j++) {
        sum += textureLoad(source, start + (j - along) * step, 0);
    }
    let count = min(params.run, extent - along);
    for (var i = 0; i < count; i++) {
        let p = along + i;
        let width = min(extent - 1, p + radius) - max(0, p - radius) + 1;
        textureStore(output, start + i * step, sum / f32(width));
        if (i + 1 == count) { break; }
        let incoming = p + 1 + radius;
        if (incoming < extent) { sum += textureLoad(source, start + (incoming - along) * step, 0); }
        let outgoing = p - radius;
        if (outgoing >= 0) { sum -= textureLoad(source, start + (outgoing - along) * step, 0); }
    }
}

// One invocation per run of a row: x counts runs, y rows.
@compute @workgroup_size(16, 16)
fn box_rows(@builtin(global_invocation_id) id: vec3u) {
    let size = vec2i(textureDimensions(source));
    let along = i32(id.x) * params.run;
    if (along >= size.x || i32(id.y) >= size.y) { return; }
    slide(vec2i(along, i32(id.y)), vec2i(1, 0), along, size.x);
}

// One invocation per run of a column: x counts columns, y runs.
@compute @workgroup_size(16, 16)
fn box_columns(@builtin(global_invocation_id) id: vec3u) {
    let size = vec2i(textureDimensions(source));
    let along = i32(id.y) * params.run;
    if (i32(id.x) >= size.x || along >= size.y) { return; }
    slide(vec2i(i32(id.x), along), vec2i(0, 1), along, size.y);
}
