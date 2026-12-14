// ReferenceRenderer.blur: a normalized Gaussian kernel of 2 · reach + 1 taps (from `weights`),
// edges clamped. blur_short handles both directions in one pass. The others run one per pass.
//
// blur_rows and blur_columns read every tap from the picture. The tiled kernels, for a reach of
// at most `most_reach`, have a workgroup write `span` pixels of a row (or column) and read the
// pixels those taps reach once, into workgroup memory. Each invocation then works out `outputs`
// neighbouring pixels, sliding a window of them along the tile: each tap's weight and each pixel
// read from workgroup memory serve all four sums. The sums are the same, in the same order. The
// `_single` and `_pair` ones do the same for a picture of one channel (r32float) or two
// (rg32float), summing only those: the first channels of the same sums.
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

// For short one- and two-channel kernels, keep the intermediate rows on the workgroup.
// The 16 × 16 outputs need at most four additional taps on each side.
alias ShortSample = {{SAMPLE}};
const short_span = 16 + 2 * 4;
var<workgroup> samples: array<ShortSample, short_span * short_span>;
var<workgroup> short_rows: array<ShortSample, 16 * short_span>;

@compute @workgroup_size(16, 16)
fn blur_short(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let r = params.reach;
    let side = 16 + 2 * r;
    let origin = 16 * vec2i(group.xy);
    let last = vec2i(textureDimensions(source)) - 1;
    for (var i = i32(index); i < side * side; i += 256) {
        let p = origin + vec2i(i % side, i / side) - r;
        samples[i] = picked(clamp(p, vec2i(0), last)).{{CHANNELS}};
    }
    workgroupBarrier();
    for (var i = i32(index); i < 16 * side; i += 256) {
        let base = i / 16 * side + i % 16;
        var sum = ShortSample(0.0);
        for (var k = 0; k <= 2 * r; k++) { sum += weights[k] * samples[base + k]; }
        short_rows[i] = sum;
    }
    workgroupBarrier();
    let p = origin + vec2i(i32(index) % 16, i32(index) / 16);
    if (any(p > last)) { return; }
    var sum = ShortSample(0.0);
    for (var k = 0; k <= 2 * r; k++) { sum += weights[k] * short_rows[i32(index) + 16 * k]; }
    textureStore(output, p, vec4f(vec2f(sum), 0.0, 0.0));
}

// A workgroup's invocations, the pixels each works out, and the pixels the workgroup writes
// (RenderPass.blurInvocations, blurOutputs, blurSpan); the widest reach its tile holds
// (RenderPass.mostTiledReach).
const invocations = 128;
const outputs = 4;
const span = 512;
const most_reach = 128;

// Where pixel `e` of the tile (of span + 2 · most_reach) is kept: by its place among each four,
// then in order. The invocations of a window's step then read pixels of the same place side by
// side, and so do they fill it: `lane` (at least a quarter of the tile, and 8 more than a
// multiple of 32) keeps the four rows of places in different banks of workgroup memory.
const lane = 200;
fn slot(e: i32) -> i32 {
    return (e & 3) * lane + (e >> 2);
}

// Four channels.
var<workgroup> tile: array<vec4f, 800>;

// Reads the pixels from `first` (along `direction`, clamped to the picture's `extent` that way)
// into the tile; `line` is the row or column.
fn fill(first: i32, line: i32, local: i32, rows: bool, extent: i32) {
    for (var i = local; i < span + 2 * params.reach; i += invocations) {
        let along = clamp(first + i, 0, extent - 1);
        tile[slot(i)] = picked(select(vec2i(line, along), vec2i(along, line), rows));
    }
}

// The sums of the four pixels from `first` of the tile, each 2 · reach + 1 taps from its own.
fn tiled(first: i32) -> array<vec4f, 4> {
    var a = vec4f(0.0);
    var b = tile[slot(first)];
    var c = tile[slot(first + 1)];
    var d = tile[slot(first + 2)];
    var sums = array<vec4f, 4>();
    for (var k = 0; k <= 2 * params.reach; k++) {
        a = b;
        b = c;
        c = d;
        d = tile[slot(first + k + 3)];
        let w = weights[k];
        sums[0] += w * a;
        sums[1] += w * b;
        sums[2] += w * c;
        sums[3] += w * d;
    }
    return sums;
}

// x counts spans of a row, y rows.
@compute @workgroup_size(128, 1)
fn blur_rows_tiled(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.x) * span;
    fill(start - params.reach, i32(group.y), local, true, size.x);
    workgroupBarrier();
    let first = outputs * local;
    if (start + first >= size.x) { return; }
    let sums = tiled(first);
    for (var j = 0; j < outputs; j++) {
        let x = start + first + j;
        if (x < size.x) { textureStore(output, vec2i(x, i32(group.y)), sums[j]); }
    }
}

// x counts columns, y spans of a column.
@compute @workgroup_size(1, 128)
fn blur_columns_tiled(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.y) * span;
    fill(start - params.reach, i32(group.x), local, false, size.y);
    workgroupBarrier();
    let first = outputs * local;
    if (start + first >= size.y) { return; }
    let sums = tiled(first);
    for (var j = 0; j < outputs; j++) {
        let y = start + first + j;
        if (y < size.y) { textureStore(output, vec2i(i32(group.x), y), sums[j]); }
    }
}

// One channel: the same as `tile`, `fill` and `tiled`, for the first channel alone.
var<workgroup> line: array<f32, 800>;

fn fill_line(first: i32, at: i32, local: i32, rows: bool, extent: i32) {
    for (var i = local; i < span + 2 * params.reach; i += invocations) {
        let along = clamp(first + i, 0, extent - 1);
        line[slot(i)] = picked(select(vec2i(at, along), vec2i(along, at), rows)).x;
    }
}

// Four consecutive pixels starting at 4 * i. The four lanes of the tile hold
// exactly these values, so the inner loop only has to advance one index.
fn four(i: i32) -> vec4f {
    return vec4f(line[i], line[i + lane], line[i + 2 * lane], line[i + 3 * lane]);
}

fn tiled_line(first: i32) -> vec4f {
    let start = first / outputs;
    var window = four(start);
    var sums = vec4f(0.0);
    var k = 0;
    // Slide by a group of four taps, in the same order as the scalar kernel.
    while (k + 4 <= 2 * params.reach) {
        let next = four(start + k / outputs + 1);
        sums += weights[k] * window;
        sums += weights[k + 1] * vec4f(window.yzw, next.x);
        sums += weights[k + 2] * vec4f(window.zw, next.xy);
        sums += weights[k + 3] * vec4f(window.w, next.xyz);
        window = next;
        k += 4;
    }
    // The odd tap count leaves either one or three taps.
    sums += weights[k] * window;
    if (k < 2 * params.reach) {
        let i = start + k / outputs + 1;
        sums += weights[k + 1] * vec4f(window.yzw, line[i]);
        sums += weights[k + 2] * vec4f(window.zw, line[i], line[i + lane]);
    }
    return sums;
}

@compute @workgroup_size(128, 1)
fn blur_rows_single(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.x) * span;
    fill_line(start - params.reach, i32(group.y), local, true, size.x);
    workgroupBarrier();
    let first = outputs * local;
    if (start + first >= size.x) { return; }
    let sums = tiled_line(first);
    for (var j = 0; j < outputs; j++) {
        let x = start + first + j;
        if (x < size.x) { textureStore(output, vec2i(x, i32(group.y)), vec4f(sums[j])); }
    }
}

@compute @workgroup_size(1, 128)
fn blur_columns_single(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.y) * span;
    fill_line(start - params.reach, i32(group.x), local, false, size.y);
    workgroupBarrier();
    let first = outputs * local;
    if (start + first >= size.y) { return; }
    let sums = tiled_line(first);
    for (var j = 0; j < outputs; j++) {
        let y = start + first + j;
        if (y < size.y) { textureStore(output, vec2i(i32(group.x), y), vec4f(sums[j])); }
    }
}

// Two channels: the same as `tile`, `fill` and `tiled`, for the first two alone.
var<workgroup> pairs: array<vec2f, 800>;

fn fill_pairs(first: i32, at: i32, local: i32, rows: bool, extent: i32) {
    for (var i = local; i < span + 2 * params.reach; i += invocations) {
        let along = clamp(first + i, 0, extent - 1);
        pairs[slot(i)] = picked(select(vec2i(at, along), vec2i(along, at), rows)).xy;
    }
}

fn tiled_pairs(first: i32) -> array<vec2f, 4> {
    // Each vector holds two pixels. Advance two taps at a time, leaving the last one.
    var a = vec4f(pairs[slot(first)], pairs[slot(first + 1)]);
    var b = vec4f(pairs[slot(first + 2)], pairs[slot(first + 3)]);
    var lo = vec4f(0.0);
    var hi = vec4f(0.0);
    for (var k = 0; k < 2 * params.reach; k += 2) {
        let next = vec4f(pairs[slot(first + k + 4)], pairs[slot(first + k + 5)]);
        lo += weights[k] * a;
        hi += weights[k] * b;
        lo += weights[k + 1] * vec4f(a.zw, b.xy);
        hi += weights[k + 1] * vec4f(b.zw, next.xy);
        a = b;
        b = next;
    }
    lo += weights[2 * params.reach] * a;
    hi += weights[2 * params.reach] * b;
    return array<vec2f, 4>(lo.xy, lo.zw, hi.xy, hi.zw);
}

@compute @workgroup_size(128, 1)
fn blur_rows_pair(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.x) * span;
    fill_pairs(start - params.reach, i32(group.y), local, true, size.x);
    workgroupBarrier();
    let first = outputs * local;
    if (start + first >= size.x) { return; }
    let sums = tiled_pairs(first);
    for (var j = 0; j < outputs; j++) {
        let x = start + first + j;
        if (x < size.x) { textureStore(output, vec2i(x, i32(group.y)), vec4f(sums[j], 0.0, 0.0)); }
    }
}

@compute @workgroup_size(1, 128)
fn blur_columns_pair(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) index: u32) {
    let size = vec2i(textureDimensions(source));
    let local = i32(index);
    let start = i32(group.y) * span;
    fill_pairs(start - params.reach, i32(group.x), local, false, size.y);
    workgroupBarrier();
    let first = outputs * local;
    if (start + first >= size.y) { return; }
    let sums = tiled_pairs(first);
    for (var j = 0; j < outputs; j++) {
        let y = start + first + j;
        if (y < size.y) { textureStore(output, vec2i(i32(group.x), y), vec4f(sums[j], 0.0, 0.0)); }
    }
}
