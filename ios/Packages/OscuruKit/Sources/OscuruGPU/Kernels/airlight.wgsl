// Average the colours at the brightest minima. The cutoff contains the
// fraction of entries tied at that value that belong in the top group.
struct Params {
    pixels: u32,
    bands: u32,
    count: u32, // Zero for the first pass, the selected sample count for the final reduction.
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var dark: texture_2d<f32>;
@group(0) @binding(3) var state: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rgba32float, write>;

var<workgroup> partial: array<vec4f, 256>;

@compute @workgroup_size(256)
fn airlight(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) lane: u32) {
    let prior = textureLoad(state, vec2i(0), 0);
    var sum = vec4f(0.0);
    if (params.count == 0u) {
        let w = textureDimensions(source).x;
        for (var i = 256u * group.x + lane; i < params.pixels; i += 256u * params.bands) {
            let p = vec2u(i % w, i / w);
            let d = textureLoad(dark, p, 0).g;
            if (d >= prior.x) {
                let weight = select(1.0, prior.y, d == prior.x);
                let rgb = max(textureLoad(source, p, 0).rgb, vec3f(0.0));
                sum += vec4f(rgb, dot(rgb, rgb)) * weight;
            }
        }
    } else {
        for (var i = lane; i < params.bands; i += 256u) {
            sum += textureLoad(source, vec2u(i, 0u), 0);
        }
    }
    partial[lane] = sum;
    workgroupBarrier();
    for (var n = 128u; n > 0u; n >>= 1u) {
        if (lane < n) { partial[lane] += partial[lane + n]; }
        workgroupBarrier();
    }
    if (lane != 0u) { return; }
    if (params.count == 0u) {
        textureStore(output, vec2u(group.x, 0u), partial[0]);
    } else {
        textureStore(output, vec2i(0), prior);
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
        textureStore(output, vec2i(1, 0), vec4f(average.rgb, trust));
    }
}
