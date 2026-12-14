// ReferenceRenderer.adaptiveMiddles. Positive float bits sort as unsigned integers.
// Selecting on luminance before the monotone log keeps all the bits of the chosen value.
//! include "color"

struct Params {
    pixels: u32,
    bands: u32,
    shift: u32,
    rank: u32,
    dark: u32,
    tail_rank: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var previous: texture_2d<f32>;
@group(0) @binding(3) var written: texture_storage_2d<rgba32float, write>;

var<workgroup> bins: array<atomic<u32>, 256>;
var<workgroup> upper: array<atomic<u32>, 256>;
var<workgroup> totals: array<vec4f, 256>;

@compute @workgroup_size(256)
fn histogram(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) lane: u32) {
    atomicStore(&bins[lane], 0u);
    atomicStore(&upper[lane], 0u);
    workgroupBarrier();
    let width = textureDimensions(source).x;
    let mask = ~(0xffffffffu >> (24u - params.shift));
    let prefix = bitcast<u32>(textureLoad(previous, vec2i(0), 0).x) & mask;
    // Both percentiles use the same bins until their prefixes diverge.
    var upper_prefix = prefix;
    if (params.tail_rank != 0u && params.shift != 24u) {
        upper_prefix = bitcast<u32>(textureLoad(previous, vec2i(1, 0), 0).x) & mask;
    }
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
        if (upper_prefix != prefix && (bits & mask) == upper_prefix) {
            atomicAdd(&upper[(bits >> params.shift) & 255u], 1u);
        }
    }
    workgroupBarrier();
    let count = f32(atomicLoad(&bins[lane]));
    let tail = select(f32(atomicLoad(&upper[lane])), count, upper_prefix == prefix);
    textureStore(written, vec2u(lane, group.x), vec4f(count, sum, chroma, tail));
}

@compute @workgroup_size(256)
fn select_byte(@builtin(local_invocation_index) lane: u32) {
    var total = vec4f(0.0);
    for (var b = 0u; b < params.bands; b++) { total += textureLoad(source, vec2u(lane, b), 0); }
    totals[lane] = total;
    workgroupBarrier();
    if (lane != 0u) { return; }
    let old = textureLoad(previous, vec2i(0), 0);
    let first = params.shift == 24u;
    let rank = select(u32(old.y), params.rank, first);
    var remaining = rank;
    var tied = 0u;
    var prefix = select(bitcast<u32>(old.x), 0u, first);
    var upper_prefix = 0u;
    var upper_rank = params.tail_rank;
    if (params.tail_rank != 0u && !first) {
        let high = textureLoad(previous, vec2i(1, 0), 0);
        upper_prefix = bitcast<u32>(high.x);
        upper_rank = u32(high.y);
    }
    var upper_remaining = upper_rank;
    var upper_below = 0u;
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
        if (params.tail_rank != 0u) {
            let n = u32(totals[i].w);
            if (upper_below <= upper_rank && upper_rank < upper_below + n) {
                upper_prefix |= i << params.shift;
                upper_remaining = upper_rank - upper_below;
            }
            upper_below += n;
        }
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
        let p99 = log2(bitcast<f32>(select(prefix, upper_prefix, params.tail_rank != 0u)));
        state = vec4f(m + 0.75 * (p90 - m - 1.5), 0.5 * (m + key), weight, p99);
    } else if (params.tail_rank != 0u) {
        textureStore(written, vec2i(1, 0), vec4f(bitcast<f32>(upper_prefix), f32(upper_remaining), 0.0, 0.0));
    }
    textureStore(written, vec2i(0), state);
}
