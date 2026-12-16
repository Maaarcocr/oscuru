// ReferenceRenderer.adaptiveMiddles. Positive float bits sort as unsigned integers.
// Selecting on luminance before the monotone log keeps all the bits of the chosen value.
//! include "tone"

struct Params {
    pixels: u32,
    bands: u32,
    shift: u32,
    rank: u32,
    dark: u32,
    tail_rank: u32,
    ev: f32,
    exposure: f32,
    balance: f32,
    original_light: u32,
    meter_shadows: u32, // 0 off, 1 lift or highlight recovery, 2 darkening
    recover_highlights: u32,
    baseline: f32,
    unpaired: f32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var previous: texture_2d<f32>;
@group(0) @binding(3) var written: texture_storage_2d<rgba32float, write>;

var<workgroup> bins: array<atomic<u32>, 256>;
var<workgroup> upper: array<atomic<u32>, 256>;
var<workgroup> totals: array<vec4f, 256>;

fn dark_contrast(g: f32, p: vec2i) -> f32 {
    let edge = vec2i(textureDimensions(source)) - vec2i(1);
    let other = shadow_peak(textureLoad(source, clamp(p, vec2i(0), edge), 0).rgb);
    return clamp(abs(g - other) - 0.5, 0.0, 3.5);
}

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
    // The first pass finds mean log light. Reuse its accumulator on
    // the last pass for the reciprocal mean, bounded relative to that key.
    // The saturation accumulator is free then for the arithmetic mean.
    // On the third pass the same pair can count dark pixels and sum their local contrast.
    let shadows = params.shift == 8u && params.tail_rank != 0u && params.meter_shadows != 0u && params.unpaired > 0.0;
    let key = textureLoad(previous, vec2i(0), 0).z;
    let meter = params.shift == 0u && params.meter_shadows != 0u;
    let ceiling = 2.0 * exp2(params.exposure);
    var lower = 0.0;
    if (meter) { lower = exp2(key - 6.0); }
    for (var i = 256u * group.x + lane; i < params.pixels; i += 256u * params.bands) {
        let rgba = textureLoad(source, vec2u(i % width, i / width), 0);
        let rgb = rgba.rgb;
        let light = select(luminance(rgb), rgba.w, params.original_light != 0u);
        let y = select(max(light, 9.5367431640625e-7), rgb.g, params.dark != 0u);
        if (params.shift == 24u && params.dark == 0u) {
            sum += log2(y);
            let peak = max(rgb.r, max(rgb.g, rgb.b));
            let least = min(rgb.r, min(rgb.g, rgb.b));
            chroma += clamp((peak - least) / max(peak, 0.005), 0.0, 1.0);
        }
        if (meter) {
            sum += 1.0 / max(y, lower);
            chroma += min(ceiling, y);
        }
        if (shadows) {
            let g = shadow_peak(rgb);
            let weight = clamp(key - 3.0 - g, 0.0, 1.0);
            sum += weight;
            if (weight > 0.0) {
                let p = vec2i(vec2u(i % width, i / width));
                let diagonal = dark_contrast(g, p - vec2i(1)) + dark_contrast(g, p + vec2i(1));
                let opposite = dark_contrast(g, p - vec2i(1, -1)) + dark_contrast(g, p + vec2i(1, -1));
                chroma += 0.25 * weight * (diagonal + opposite);
            }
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

// ReferenceRenderer.frameRecovery. Evaluate the frame-wide term once, before
// the same exposure correction is applied to every pixel in every tile.
fn frame_recovery(key: f32, p90: f32, p99: f32, saturation: f32, sum: f32) -> f32 {
    let contrast = smoothstep(1.0, 2.0, p90 - key);
    let level = select(p90, p90 - 0.5 * params.exposure, params.ev > 0.0);
    let headroom = 1.0 - smoothstep(-3.0, 0.6, level) + contrast * smoothstep(1.75, 4.25, -level);
    let weight = smoothstep(0.45, 0.62, saturation + 0.25 * contrast) * headroom;
    let isolated = smoothstep(0.65, 1.8, p99 - p90) * (1.0 - smoothstep(-1.5, -0.25, p90));
    let ev = params.ev - 0.38 * min(0.0, params.ev) * isolated;
    var recovery = ev * select(weight, min(weight, 1.0), ev > 0.0);
    if (params.meter_shadows != 0u) {
        let dark = params.exposure - p90;
        let gap = max(1.0, p90 - key);
        let excess = key + log2(sum / f32(params.pixels)) - 0.422 * gap * gap;
        let tail = smoothstep(1.0 / 3.0, 0.5, excess);
        let dim = smoothstep(2.5, 4.0, dark);
        let balance = params.balance - max(0.0, params.balance) * dim * (1.0 - contrast);
        let shared_ev = 1.0 / 3.0 * balance * tail * smoothstep(1.0, 2.5, dark);
        recovery += shared_ev - clamp(shared_ev, min(0.0, recovery), max(0.0, recovery));
        recovery *= 1.0 - 0.85 * tail * smoothstep(4.0, 5.25, dark);
    }
    return recovery;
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
        let p99 = log2(bitcast<f32>(select(prefix, upper_prefix, params.tail_rank != 0u)));
        let recovery = frame_recovery(key, p90, select(p90, p99, params.recover_highlights != 0u), saturation, sum);
        state = vec4f(m + 0.75 * (p90 - m - 1.5), 0.5 * (m + key), recovery, p99);
        if (params.meter_shadows != 0u) {
            let spread = clamp(log2(chroma / f32(params.pixels)) - key, 0.0, 5.0);
            let dark = key + log2(sum / f32(params.pixels));
            if (params.meter_shadows == 2u) {
                let broad = smoothstep(0.625, 1.875, spread);
                let dim = smoothstep(4.0, 6.0, params.exposure - key);
                let flat = shadow_flat_weight(spread, params.exposure - p90);
                let signal = smoothstep(-7.0, -6.0, p90 - params.exposure - params.baseline);
                state.z *= signal * (1.0 - 0.8 * broad * (1.0 - dim)) * (1.0 - 0.875 * flat);
            }
            var extra = 0.0;
            if (params.unpaired > 0.0 && params.tail_rank != 0u) {
                let pair = textureLoad(previous, vec2i(1, 0), 0).zw;
                let noise = smoothstep(0.25, 0.75, pair.y / max(0.001, pair.x));
                let sparse = smoothstep(1.0, 2.5, p99 - p90);
                let area = smoothstep(0.004, 0.030 - 0.012 * sparse, pair.x) * smoothstep(0.004, 0.022, pair.y);
                let dim = smoothstep(0.40, 0.65, spread) * (1.0 - smoothstep(1.125, 1.625, spread));
                let quiet = smoothstep(0.5, 1.75, params.exposure - p90);
                let amount = mix(0.875, 1.625, smoothstep(-4.0, -2.5, p90 - params.exposure));
                let flat = shadow_flat_weight(spread, params.exposure - p90);
                let ordinary = smoothstep(-1.0, 0.0, params.exposure) * smoothstep(0.375, 0.875, params.unpaired);
                extra = (amount * area * noise * dim * quiet - 0.875 * flat * ordinary) * params.unpaired;
            }
            textureStore(written, vec2i(1, 0), vec4f(spread, dark, saturation, extra));
        }
    } else if (params.tail_rank != 0u) {
        let pair = vec2f(sum, chroma) / f32(params.pixels);
        textureStore(written, vec2i(1, 0), vec4f(bitcast<f32>(upper_prefix), f32(upper_remaining), pair));
    }
    textureStore(written, vec2i(0), state);
}
