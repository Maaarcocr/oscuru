// Luminance, one level: the edge-avoiding à trous step (5 × 5 B3 taps at the spacing, each weighted
// down by its difference from the centre against the noise that difference carries), then the
// detail's energy against the noise the level carries. The taps come from a lattice tile. The
// noise is read from the level's local means K_{j+1}: the previous ones (K_j) smoothed at the
// spacing, from the same taps (as noise_smooth sums them); written on for the next level when it
// needs them (flags 1).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var means: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var next_means: texture_storage_2d<{{FORMAT2}}, write>;

// Each place's luminance (w) and local means (xyz).
var<workgroup> places: array<vec4f, tile_places>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        let q = tile_place(first, i);
        places[i] = vec4f(textureLoad(means, q, 0).xyz, textureLoad(state, q, 0).x);
    }
    workgroupBarrier();
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var m = vec3f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        var row = vec3f(0.0);
        for (var kx = 0; kx < 5; kx++) {
            row += b3(kx) * places[tile_tap(l, kx, ky)].xyz;
        }
        m += b3(ky) * row;
    }
    if ((params.flags & 1) != 0) { textureStore(next_means, p, vec4f(m, 0.0)); }
    let s = variance(m);
    // a: the variance of differences between taps per unit variance of each colour; b: the level's
    // detail's.
    let range = max(dot(params.a.xyz, s), 1e-20);
    let detail_variance = max(dot(params.b.xyz, s), 1e-20);
    let k = params.range / range;
    let c0 = places[tile_tap(l, 2, 2)].w;
    var acc = 0.0;
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        for (var kx = 0; kx < 5; kx++) {
            let c = places[tile_tap(l, kx, ky)].w;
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
