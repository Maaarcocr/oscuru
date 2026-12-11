// Luminance, one level: the edge-avoiding à trous step (5 × 5 B3 taps at the spacing, each weighted
// down by its difference from the centre against the noise that difference carries), then the
// detail's energy against the noise the level carries.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var means: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let s = variance(textureLoad(means, p, 0).xyz);
    // a: the variance of differences between taps per unit variance of each colour; b: the level's
    // detail's.
    let range = max(params.range_factor * dot(params.a.xyz, s), 1e-20);
    let detail_variance = max(dot(params.b.xyz, s), 1e-20);
    let k = params.range / range;
    let c0 = textureLoad(state, p, 0).x;
    var acc = 0.0;
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        let y = tap(p.y, ky, params.size.y);
        for (var kx = 0; kx < 5; kx++) {
            let c = textureLoad(state, vec2i(tap(p.x, kx, params.size.x), y), 0).x;
            let d = c0 - c;
            let w = b3(ky) * b3(kx) * exp(k * d * d);
            acc += w * c;
            sum += w;
        }
    }
    let next = acc / sum;
    let detail = c0 - next;
    let z = detail * detail / (params.detail_factor * detail_variance);
    textureStore(output, p, vec4f(next, min(z, 60000.0), 0.0, 0.0));
}
