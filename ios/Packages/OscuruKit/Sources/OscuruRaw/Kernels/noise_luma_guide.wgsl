// Luminance, finest level of a Bayer picture, first: each pixel's own noise variance (from its
// Bayer site, at the local level), and a 3 × 3 guide weighted by it, with the guide's variance.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var means: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

// a…d: each site's luminance variance per unit variance of each colour.
fn own_variance(q: vec2i) -> f32 {
    let s = variance(textureLoad(means, q, 0).xyz);
    var coefficients: vec4f;
    switch site(q) {
        case 0: { coefficients = params.a; }
        case 1: { coefficients = params.b; }
        case 2: { coefficients = params.c; }
        default: { coefficients = params.d; }
    }
    return max(dot(coefficients.xyz, s), 1e-20);
}

fn weight3(k: i32) -> f32 { return select(0.25, 0.5, k == 1); }

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var num = 0.0;
    var den = 0.0;
    var den2 = 0.0;
    for (var ky = 0; ky < 3; ky++) {
        let y = mirror(p.y + ky - 1, params.size.y);
        for (var kx = 0; kx < 3; kx++) {
            let q = vec2i(mirror(p.x + kx - 1, params.size.x), y);
            let b = weight3(ky) * weight3(kx);
            let w = b / own_variance(q);
            num += w * textureLoad(state, q, 0).x;
            den += w;
            den2 += b * w;
        }
    }
    // e.x: how much more variance the guide carries than independent pixels would give it.
    textureStore(output, p, vec4f(num / den, params.e.x * den2 / (den * den), own_variance(p), 0.0));
}
