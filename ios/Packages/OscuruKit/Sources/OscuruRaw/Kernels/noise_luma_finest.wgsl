// Luminance, finest level of a Bayer picture: a 5 × 5 edge-avoiding average on the guide, its taps
// weighted by their own noise too; then the detail's energy against the pixel's own variance.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var guide: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let centre = textureLoad(guide, p, 0);
    var acc = 0.0;
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        let y = tap(p.y, ky, params.size.y);
        for (var kx = 0; kx < 5; kx++) {
            let q = vec2i(tap(p.x, kx, params.size.x), y);
            let g = textureLoad(guide, q, 0);
            let d = centre.x - g.x;
            let w = b3(ky) * b3(kx) * exp(params.range * d * d / (centre.y + g.y)) / g.z;
            acc += w * textureLoad(state, q, 0).x;
            sum += w;
        }
    }
    let next = acc / sum;
    let detail = textureLoad(state, p, 0).x - next;
    // a: the finest detail's variance against its pixel's own, per site.
    let z = detail * detail / (params.a[site(p)] * centre.z);
    textureStore(output, p, vec4f(next, min(z, 60000.0), 0.0, 0.0));
}
