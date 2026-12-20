// Luminance, finest level of a Bayer picture: a 5 × 5 edge-avoiding average on the guide, its taps
// weighted by their own noise too; then the detail's energy against the pixel's own variance. The
// taps come from a lattice tile (spacing 1).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var guide: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;

// Each place's guide (x), the guide's variance (y), its own variance (z) and its luminance (w).
var<workgroup> places: array<vec4f, tile_places>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        let q = tile_place(first, i);
        places[i] = vec4f(textureLoad(guide, q, 0).xyz, textureLoad(state, q, 0).x);
    }
    workgroupBarrier();
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let centre = places[tile_tap(l, 2, 2)];
    var acc = 0.0;
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        for (var kx = 0; kx < 5; kx++) {
            let g = places[tile_tap(l, kx, ky)];
            let d = centre.x - g.x;
            let w = b3(ky) * b3(kx) * exp(params.range * d * d / (centre.y + g.y)) / g.z;
            acc += w * g.w;
            sum += w;
        }
    }
    let next = acc / sum;
    let detail = centre.w - next;
    // a: the finest detail's variance against its pixel's own, per site.
    let z = detail * detail / (params.a[site(p)] * centre.z);
    textureStore(output, p, vec4f(next, min(z, 60000.0), 0.0, 0.0));
}

@compute @workgroup_size(16, 16)
fn direct(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u) {
    let p = direct_pixel(group, lid);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let centre = vec4f(textureLoad(guide, p, 0).xyz, textureLoad(state, p, 0).x);
    var acc = 0.0;
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        for (var kx = 0; kx < 5; kx++) {
            let q = direct_at(p, kx, ky);
            let g = vec4f(textureLoad(guide, q, 0).xyz, textureLoad(state, q, 0).x);
            let d = centre.x - g.x;
            let w = b3(ky) * b3(kx) * exp(params.range * d * d / (centre.y + g.y)) / g.z;
            acc += w * g.w;
            sum += w;
        }
    }
    let next = acc / sum;
    let detail = centre.w - next;
    let z = detail * detail / (params.a[site(p)] * centre.z);
    textureStore(output, p, vec4f(next, min(z, 60000.0), 0.0, 0.0));
}
