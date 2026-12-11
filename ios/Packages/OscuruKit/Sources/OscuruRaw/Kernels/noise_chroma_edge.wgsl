// Colour, one level: the edge-avoiding step of both colour differences, its taps weighted down by
// the (denoised) luminance's difference and by the colours' own, then the details' shared energy.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var guide: texture_2d<f32>;
@group(0) @binding(3) var means: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let s = variance(textureLoad(means, p, 0).xyz);
    // a, b, c: the variance of differences between taps of Y, R − G and B − G; d, e: of the colour
    // differences' detail; per unit variance of each colour.
    let sy = params.range / max(dot(params.a.xyz, s), 1e-20);
    let sa = params.colour_range / max(params.range_factor * dot(params.b.xyz, s), 1e-20);
    let sb = params.colour_range / max(params.range_factor * dot(params.c.xyz, s), 1e-20);
    let g0 = textureLoad(guide, p, 0).x;
    let c0 = textureLoad(state, p, 0).xy;
    var acc = vec2f(0.0);
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        let y = tap(p.y, ky, params.size.y);
        for (var kx = 0; kx < 5; kx++) {
            let q = vec2i(tap(p.x, kx, params.size.x), y);
            let dg = g0 - textureLoad(guide, q, 0).x;
            let c = textureLoad(state, q, 0).xy;
            let d = c0 - c;
            let w = b3(ky) * b3(kx) * exp(sy * dg * dg + sa * d.x * d.x + sb * d.y * d.y);
            acc += w * c;
            sum += w;
        }
    }
    let next = acc / sum;
    let detail = c0 - next;
    let va = max(dot(params.d.xyz, s), 1e-20);
    let vb = max(dot(params.e.xyz, s), 1e-20);
    let z = (detail.x * detail.x / va + detail.y * detail.y / vb) / (2.0 * params.detail_factor);
    textureStore(output, p, vec4f(next.x, min(z, 60000.0), next.y, 0.0));
}
