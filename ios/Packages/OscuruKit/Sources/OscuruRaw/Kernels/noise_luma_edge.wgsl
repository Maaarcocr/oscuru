// Luminance, one level: the edge-avoiding à trous step (5 × 5 B3 taps at the spacing, each weighted
// down by its difference from the centre against the noise that difference carries), then the
// detail's energy against the noise the level carries. The taps come from a lattice tile.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var means: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

var<workgroup> places: array<f32, tile_places>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        places[i] = textureLoad(state, tile_place(first, i), 0).x;
    }
    workgroupBarrier();
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let s = variance(textureLoad(means, p, 0).xyz);
    // a: the variance of differences between taps per unit variance of each colour; b: the level's
    // detail's.
    let range = max(dot(params.a.xyz, s), 1e-20);
    let detail_variance = max(dot(params.b.xyz, s), 1e-20);
    let k = params.range / range;
    let c0 = places[tile_tap(l, 2, 2)];
    var acc = 0.0;
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        for (var kx = 0; kx < 5; kx++) {
            let c = places[tile_tap(l, kx, ky)];
            let d = c0 - c;
            let w = b3(ky) * b3(kx) * exp(k * d * d);
            acc += w * c;
            sum += w;
        }
    }
    let next = acc / sum;
    let detail = c0 - next;
    let z = detail * detail / detail_variance;
    textureStore(output, p, vec4f(next, min(z, 60000.0), 0.0, 0.0));
}
