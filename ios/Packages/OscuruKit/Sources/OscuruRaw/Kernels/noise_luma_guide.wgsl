// Luminance, finest level of a Bayer picture, first: each pixel's own noise variance (from its
// Bayer site, at the local level), and a 3 × 3 guide weighted by it, with the guide's variance.
// Each place of a lattice tile (spacing 1) works its own variance out once.

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var means: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

// Each place's luminance (x) and own variance (y).
var<workgroup> places: array<vec2f, tile_places>;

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
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        let q = tile_place(first, i);
        places[i] = vec2f(textureLoad(state, q, 0).x, own_variance(q));
    }
    workgroupBarrier();
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var num = 0.0;
    var den = 0.0;
    var den2 = 0.0;
    for (var ky = 0; ky < 3; ky++) {
        for (var kx = 0; kx < 3; kx++) {
            let t = places[tile_tap(l, kx + 1, ky + 1)];
            let b = weight3(ky) * weight3(kx);
            let w = b / t.y;
            num += w * t.x;
            den += w;
            den2 += b * w;
        }
    }
    // e.x: how much more variance the guide carries than independent pixels would give it.
    textureStore(output, p, vec4f(num / den, params.e.x * den2 / (den * den), places[tile_tap(l, 2, 2)].y, 0.0));
}

@compute @workgroup_size(16, 16)
fn direct(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u) {
    let p = direct_pixel(group, lid);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var num = 0.0;
    var den = 0.0;
    var den2 = 0.0;
    for (var ky = 0; ky < 3; ky++) {
        for (var kx = 0; kx < 3; kx++) {
            let q = direct_at(p, kx + 1, ky + 1);
            let t = vec2f(textureLoad(state, q, 0).x, own_variance(q));
            let b = weight3(ky) * weight3(kx);
            let w = b / t.y;
            num += w * t.x;
            den += w;
            den2 += b * w;
        }
    }
    textureStore(output, p, vec4f(num / den, params.e.x * den2 / (den * den), own_variance(p), 0.0));
}
