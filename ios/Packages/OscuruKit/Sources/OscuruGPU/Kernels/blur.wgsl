// ReferenceRenderer.blur, one direction per pass: a normalized Gaussian kernel of 2 · reach + 1
// taps (from `weights`), edges clamped.
//
// blur_rows and blur_columns read every tap from the picture. The tiled kernels, for a reach of
// at most `most_reach`, have a workgroup write `span` pixels of a row (or column) and read the
// pixels those taps reach once, into workgroup memory, where each invocation then reads its
// taps: the same sums, in the same order, with a pixel read about three times instead of
// 2 · reach + 1. The `_single` and `_pair` ones do the same for a picture of one channel
// (r32float) or two (rg32float), summing only those: the first channels of the same sums.
//
// Every kernel reads its source through `mode` (fields.wgsl): AS_IS for a field already made, or
// a field taken straight from a picture as it is read, which then needs no texture of its own.

//! include "common"
//! include "fields"

struct Params {
    rect: vec4i,
    reach: i32,
    mode: u32,
    threshold: f32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var<storage, read> weights: array<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

// The source's pixel at `p`, through `mode`.
fn picked(p: vec2i) -> vec4f {
    return field_of(params.mode, textureLoad(source, p, 0), params.threshold);
}

fn blurred(texel: vec2i, direction: vec2i) -> vec4f {
    let size = vec2i(textureDimensions(source));
    var sum = vec4f(0.0);
    for (var k = -params.reach; k <= params.reach; k++) {
        sum += weights[k + params.reach] * picked(clamp(texel + k * direction, vec2i(0), size - vec2i(1)));
    }
    return sum;
}

@compute @workgroup_size(16, 16)
fn blur_rows(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, blurred(texel, vec2i(1, 0)));
}

@compute @workgroup_size(16, 16)
fn blur_columns(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, blurred(texel, vec2i(0, 1)));
}

// The pixels a workgroup writes, and the widest reach its tile holds (RenderPass.mostTiledReach).
const span = 128;
const most_reach = 128;
var<workgroup> tile: array<vec4f, 384>;

// Reads the pixels from `first` (along `direction`, clamped to the picture's `extent` that way)
// into the tile; `line` is the row or column.
fn fill(first: i32, line: i32, local: i32, rows: bool, extent: i32) {
    for (var i = local; i < span + 2 * params.reach; i += span) {
        let along = clamp(first + i, 0, extent - 1);
        tile[i] = picked(select(vec2i(line, along), vec2i(along, line), rows));
    }
}

fn tiled(local: i32) -> vec4f {
    var sum = vec4f(0.0);
    for (var k = 0; k <= 2 * params.reach; k++) {
        sum += weights[k] * tile[local + k];
    }
    return sum;
}

// x counts spans of a row, y rows.
@compute @workgroup_size(128, 1)
fn blur_rows_tiled(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.x) * span;
    fill(start - params.reach, i32(group.y), local, true, size.x);
    workgroupBarrier();
    let x = start + local;
    if (x >= size.x) { return; }
    textureStore(output, vec2i(x, i32(group.y)), tiled(local));
}

// x counts columns, y spans of a column.
@compute @workgroup_size(1, 128)
fn blur_columns_tiled(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.y) * span;
    fill(start - params.reach, i32(group.x), local, false, size.y);
    workgroupBarrier();
    let y = start + local;
    if (y >= size.y) { return; }
    textureStore(output, vec2i(i32(group.x), y), tiled(local));
}

// One channel: the same as `tile`, `fill` and `tiled`, for the first channel alone.
var<workgroup> line: array<f32, 384>;

fn fill_line(first: i32, at: i32, local: i32, rows: bool, extent: i32) {
    for (var i = local; i < span + 2 * params.reach; i += span) {
        let along = clamp(first + i, 0, extent - 1);
        line[i] = picked(select(vec2i(at, along), vec2i(along, at), rows)).x;
    }
}

fn tiled_line(local: i32) -> f32 {
    var sum = 0.0;
    for (var k = 0; k <= 2 * params.reach; k++) {
        sum += weights[k] * line[local + k];
    }
    return sum;
}

@compute @workgroup_size(128, 1)
fn blur_rows_single(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.x) * span;
    fill_line(start - params.reach, i32(group.y), local, true, size.x);
    workgroupBarrier();
    let x = start + local;
    if (x >= size.x) { return; }
    textureStore(output, vec2i(x, i32(group.y)), vec4f(tiled_line(local)));
}

@compute @workgroup_size(1, 128)
fn blur_columns_single(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.y) * span;
    fill_line(start - params.reach, i32(group.x), local, false, size.y);
    workgroupBarrier();
    let y = start + local;
    if (y >= size.y) { return; }
    textureStore(output, vec2i(i32(group.x), y), vec4f(tiled_line(local)));
}

// Two channels: the same as `tile`, `fill` and `tiled`, for the first two alone.
var<workgroup> pairs: array<vec2f, 384>;

fn fill_pairs(first: i32, at: i32, local: i32, rows: bool, extent: i32) {
    for (var i = local; i < span + 2 * params.reach; i += span) {
        let along = clamp(first + i, 0, extent - 1);
        pairs[i] = picked(select(vec2i(at, along), vec2i(along, at), rows)).xy;
    }
}

fn tiled_pairs(local: i32) -> vec2f {
    var sum = vec2f(0.0);
    for (var k = 0; k <= 2 * params.reach; k++) {
        sum += weights[k] * pairs[local + k];
    }
    return sum;
}

@compute @workgroup_size(128, 1)
fn blur_rows_pair(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.x) * span;
    fill_pairs(start - params.reach, i32(group.y), local, true, size.x);
    workgroupBarrier();
    let x = start + local;
    if (x >= size.x) { return; }
    textureStore(output, vec2i(x, i32(group.y)), vec4f(tiled_pairs(local), 0.0, 0.0));
}

@compute @workgroup_size(1, 128)
fn blur_columns_pair(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.y) * span;
    fill_pairs(start - params.reach, i32(group.x), local, false, size.y);
    workgroupBarrier();
    let y = start + local;
    if (y >= size.y) { return; }
    textureStore(output, vec2i(i32(group.x), y), vec4f(tiled_pairs(local), 0.0, 0.0));
}
