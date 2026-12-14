// Average the colours at the brightest minima. The cutoff contains the
// fraction of entries tied at that value that belong in the top group.
struct Params {
    pixels: u32,
    bands: u32,
    count: u32, // Zero for the first pass, the selected sample count for the final reduction.
    radius: f32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var dark: texture_2d<f32>;
@group(0) @binding(3) var state: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rgba32float, write>;

var<workgroup> partial: array<vec4f, 256>;
var<workgroup> surrounds: array<vec4f, 256>;

// A white core can hide the colour of a light. At the corners of its
// neighbourhood take the least of each channel to reject spill from the core.
fn corners(p: vec2i, r: i32) -> vec3f {
    let edge = vec2i(textureDimensions(source)) - 1;
    let lo = max(p - r, vec2i(0));
    let hi = min(p + r, edge);
    let a = min(textureLoad(source, lo, 0).rgb, textureLoad(source, hi, 0).rgb);
    let b = min(textureLoad(source, vec2i(lo.x, hi.y), 0).rgb, textureLoad(source, vec2i(hi.x, lo.y), 0).rgb);
    return max(min(a, b), vec3f(0.0));
}

@compute @workgroup_size(256)
fn airlight(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) lane: u32) {
    let prior = textureLoad(state, vec2i(0), 0);
    var sum = vec4f(0.0);
    var surround = vec4f(0.0);
    if (params.count == 0u) {
        let w = textureDimensions(source).x;
        for (var i = 256u * group.x + lane; i < params.pixels; i += 256u * params.bands) {
            let p = vec2u(i % w, i / w);
            let d = textureLoad(dark, p, 0).g;
            if (d < 0.55 * prior.x) { continue; }
            let rgb = max(textureLoad(source, p, 0).rgb, vec3f(0.0));
            if (d >= prior.x) {
                sum += vec4f(rgb, dot(rgb, rgb)) * select(1.0, prior.y, d == prior.x);
            }
            // Use a soft cutoff for the much smaller set of bright cores.
            // Rounding a radius or crossing a rank must not switch a light on or off.
            let least = min(rgb.r, min(rgb.g, rgb.b));
            let saturation = 1.0 - least / max(1e-8, max(rgb.r, max(rgb.g, rgb.b)));
            let weight = smoothstep(0.55, 1.30, d / max(prior.x, 1e-6))
                       * smoothstep(3.0, 7.0, least / max(d, 1e-6))
                       * (1.0 - smoothstep(0.05, 0.22, saturation));
            if (weight > 0.0) {
                let r = i32(params.radius);
                let rim = mix(corners(vec2i(p), r), corners(vec2i(p), r + 1), fract(params.radius));
                surround += vec4f(rim, 1.0) * weight;
            }
        }
    } else {
        for (var i = lane; i < params.bands; i += 256u) {
            sum += textureLoad(source, vec2u(i, 0u), 0);
            surround += textureLoad(source, vec2u(i, 1u), 0);
        }
    }
    partial[lane] = sum;
    surrounds[lane] = surround;
    workgroupBarrier();
    for (var n = 128u; n > 0u; n >>= 1u) {
        if (lane < n) {
            partial[lane] += partial[lane + n];
            surrounds[lane] += surrounds[lane + n];
        }
        workgroupBarrier();
    }
    if (lane != 0u) { return; }
    if (params.count == 0u) {
        textureStore(output, vec2u(group.x, 0u), partial[0]);
        textureStore(output, vec2u(group.x, 1u), surrounds[0]);
    } else {
        textureStore(output, vec2i(0), prior);
        if (textureDimensions(state).x > 1u) {
            textureStore(output, vec2i(1, 0), textureLoad(state, vec2i(1, 0), 0));
        }
        // Compare the colour cast to the variance of the brightest samples.
        // Strongly coloured lights and overexposed areas can mislead this estimate.
        let average = partial[0] / f32(params.count);
        let white = dot(average.rgb, vec3f(1.0 / 3.0));
        let difference = average.rgb - vec3f(white);
        let signal = dot(difference, difference);
        let scatter = max(0.0, average.w - dot(average.rgb, average.rgb));
        let confidence = signal / max(1e-12, signal + scatter);
        let low = min(average.r, min(average.g, average.b));
        let high = max(average.r, max(average.g, average.b));
        let limit = min(1.0, low / max(1e-9, high - low));
        let trust = confidence * limit / max(1.0, white);
        // Require colour that stands out against the ambient level, with
        // support from more than a single bright pixel. Discount part of
        // the common white component while preserving the rim's mean light.
        let rim = surrounds[0].rgb / max(surrounds[0].w, 1e-6);
        let count = max(0.0, surrounds[0].w - 1.0);
        let support = count / (count + 0.1 * f32(params.count));
        let floor_rgb = min(rim.r, min(rim.g, rim.b));
        let spread = max(rim.r, max(rim.g, rim.b)) - floor_rgb;
        let weight = smoothstep(0.28, 0.45, spread * support / max(white, 1e-6));
        let colour = rim - vec3f(0.5 * floor_rgb);
        let level = dot(rim, vec3f(1.0 / 3.0));
        let light = colour * (level / max(dot(colour, vec3f(1.0 / 3.0)), 1e-12));
        textureStore(output, vec2i(2, 0), mix(vec4f(average.rgb, trust), vec4f(light, 1.0), weight));
    }
}
