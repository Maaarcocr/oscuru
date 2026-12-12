// EdgeSnap.boxMean, one direction per pass: the mean over a window of 2 · radius + 1 pixels
// clipped to the picture (the two passes give the mean over the clipped square).
//
// Each invocation works along a run of `run` pixels of a row (or column), sliding the window: the
// sum over the first pixel's window, then for each next pixel the one that comes in added and the
// one that leaves taken off, so a pixel costs about two loads whatever the radius. Runs are short,
// so the sum's rounding never builds up. With runs of one pixel, each window is summed whole, in
// the same order wherever the picture starts (RenderPass.boxMean). The tiled kernels sum each
// window whole too, in the same order, from workgroup memory: a workgroup reads the `span` pixels of
// a row (or column) it writes and `radius` more either side once, instead of each invocation reading
// its 2 · radius + 1.

//! include "common"

struct Params {
    rect: vec4i,
    radius: i32,
    run: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

fn value_at(p: vec2i) -> vec4f {
    return textureLoad(source, p, 0);
}

fn picture_size() -> vec2i {
    return vec2i(textureDimensions(source));
}

//! include "box_core"
