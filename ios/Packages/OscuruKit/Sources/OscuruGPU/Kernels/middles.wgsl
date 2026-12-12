// ReferenceRenderer.adaptiveMiddles. Positive float bits sort as unsigned integers.
// Selecting on luminance before the monotone log keeps all the bits of the chosen value.
//! include "color"

struct Params {
    pixels: u32,
    bands: u32,
    shift: u32,
    rank: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var previous: texture_2d<f32>;
@group(0) @binding(3) var written: texture_storage_2d<rgba32float, write>;

var<workgroup> bins: array<atomic<u32>, 256>;
var<workgroup> totals: array<vec2f, 256>;

@compute @workgroup_size(256)
fn histogram(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) lane: u32) {
    atomicStore(&bins[lane], 0u);
    workgroupBarrier();
    let width = textureDimensions(source).x;
    let mask = ~(0xffffffffu >> (24u - params.shift));
    let prefix = bitcast<u32>(textureLoad(previous, vec2i(0), 0).x) & mask;
    var sum = 0.0;
    for (var i = 256u * group.x + lane; i < params.pixels; i += 256u * params.bands) {
        let rgb = textureLoad(source, vec2u(i % width, i / width), 0).rgb;
        let y = max(luminance(rgb), 9.5367431640625e-7);
        if (params.shift == 24u) { sum += log2(y); }
        let bits = bitcast<u32>(y);
        if ((bits & mask) == prefix) { atomicAdd(&bins[(bits >> params.shift) & 255u], 1u); }
    }
    workgroupBarrier();
    textureStore(written, vec2u(lane, group.x), vec4f(f32(atomicLoad(&bins[lane])), sum, 0.0, 0.0));
}

@compute @workgroup_size(256)
fn select_byte(@builtin(local_invocation_index) lane: u32) {
    var total = vec2f(0.0);
    for (var b = 0u; b < params.bands; b++) { total += textureLoad(source, vec2u(lane, b), 0).xy; }
    totals[lane] = total;
    workgroupBarrier();
    if (lane != 0u) { return; }
    let old = textureLoad(previous, vec2i(0), 0);
    let first = params.shift == 24u;
    let rank = select(u32(old.y), params.rank, first);
    var remaining = rank;
    var prefix = select(bitcast<u32>(old.x), 0u, first);
    var sum = 0.0;
    var below = 0u;
    for (var i = 0u; i < 256u; i++) {
        let count = u32(totals[i].x);
        if (below <= rank && rank < below + count) {
            prefix |= i << params.shift;
            remaining = rank - below;
        }
        below += count;
        sum += totals[i].y;
    }
    let key = select(old.z, sum / f32(params.pixels), first);
    let y = bitcast<f32>(prefix);
    var state = vec4f(y, f32(remaining), key, 0.0);
    if (params.shift == 0u) {
        let m = -2.4739311883324122; // log₂ 0.18
        state = vec4f(m + 0.75 * (log2(y) - m - 1.5), 0.5 * (m + key), 0.0, 0.0);
    }
    textureStore(written, vec2i(0), state);
}
