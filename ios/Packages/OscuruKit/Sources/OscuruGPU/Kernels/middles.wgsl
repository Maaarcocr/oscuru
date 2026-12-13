// ReferenceRenderer.adaptiveMiddles. Positive float bits sort as unsigned integers.
// Selecting on luminance before the monotone log keeps all the bits of the chosen value.
//! include "color"

struct Params {
    pixels: u32,
    bands: u32,
    shift: u32,
    rank: u32,
    dark: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var previous: texture_2d<f32>;
@group(0) @binding(3) var written: texture_storage_2d<rgba32float, write>;

var<workgroup> bins: array<atomic<u32>, 256>;
var<workgroup> totals: array<vec3f, 256>;

@compute @workgroup_size(256)
fn histogram(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) lane: u32) {
    atomicStore(&bins[lane], 0u);
    workgroupBarrier();
    let width = textureDimensions(source).x;
    let mask = ~(0xffffffffu >> (24u - params.shift));
    let prefix = bitcast<u32>(textureLoad(previous, vec2i(0), 0).x) & mask;
    var sum = 0.0;
    var chroma = 0.0;
    for (var i = 256u * group.x + lane; i < params.pixels; i += 256u * params.bands) {
        let rgb = textureLoad(source, vec2u(i % width, i / width), 0).rgb;
        let y = select(max(luminance(rgb), 9.5367431640625e-7), rgb.g, params.dark != 0u);
        if (params.shift == 24u && params.dark == 0u) {
            sum += log2(y);
            let peak = max(rgb.r, max(rgb.g, rgb.b));
            let least = min(rgb.r, min(rgb.g, rgb.b));
            chroma += clamp((peak - least) / max(peak, 0.005), 0.0, 1.0);
        }
        let bits = bitcast<u32>(y);
        if ((bits & mask) == prefix) { atomicAdd(&bins[(bits >> params.shift) & 255u], 1u); }
    }
    workgroupBarrier();
    textureStore(written, vec2u(lane, group.x), vec4f(f32(atomicLoad(&bins[lane])), sum, chroma, 0.0));
}

@compute @workgroup_size(256)
fn select_byte(@builtin(local_invocation_index) lane: u32) {
    var total = vec3f(0.0);
    for (var b = 0u; b < params.bands; b++) { total += textureLoad(source, vec2u(lane, b), 0).xyz; }
    totals[lane] = total;
    workgroupBarrier();
    if (lane != 0u) { return; }
    let old = textureLoad(previous, vec2i(0), 0);
    let first = params.shift == 24u;
    let rank = select(u32(old.y), params.rank, first);
    var remaining = rank;
    var tied = 0u;
    var prefix = select(bitcast<u32>(old.x), 0u, first);
    var sum = 0.0;
    var below = 0u;
    var chroma = 0.0;
    for (var i = 0u; i < 256u; i++) {
        let count = u32(totals[i].x);
        if (below <= rank && rank < below + count) {
            prefix |= i << params.shift;
            remaining = rank - below;
            tied = count;
        }
        below += count;
        sum += totals[i].y;
        chroma += totals[i].z;
    }
    let key = select(old.z, sum / f32(params.pixels), first);
    let y = bitcast<f32>(prefix);
    let saturation = select(old.w, chroma / f32(params.pixels), first);
    var state = vec4f(y, f32(remaining), key, saturation);
    if (params.shift == 0u && params.dark != 0u) {
        state = vec4f(y, f32(tied - remaining) / f32(max(tied, 1u)), 0.0, 0.0);
    } else if (params.shift == 0u) {
        let m = -2.4739311883324122; // log₂ 0.18
        let p90 = log2(y);
        let contrast = smoothstep(1.0, 2.0, p90 - key);
        let headroom = 1.0 - smoothstep(-3.0, 0.6, p90) + contrast * smoothstep(1.75, 4.25, -p90);
        let weight = smoothstep(0.45, 0.62, saturation + 0.25 * contrast) * headroom;
        state = vec4f(m + 0.75 * (p90 - m - 1.5), 0.5 * (m + key), weight, smoothstep(2.0, 3.0, p90 - key));
    }
    textureStore(written, vec2i(0), state);
}
