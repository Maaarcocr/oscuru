// Colour, one level: the edge-avoiding step of both colour differences, its taps weighted down by
// the (denoised) luminance's difference and by the colours' own, then the details' shared energy.
// The taps come from a lattice tile. The level's guide is K′_j; the noise is read from its local
// means K′_{j+1}, K′_j smoothed at the spacing from the same taps (as noise_smooth sums them),
// which guide the next level: written on for it when there is one (flags 1).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var guide: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var next_guide: texture_storage_2d<{{FORMAT2}}, write>;

// Each place's guide (x: the denoised luminance, y and z: the colour differences, for the means)
// and its colour differences' level (w and colours).
var<workgroup> places: array<vec4f, tile_places>;
var<workgroup> colours: array<f32, tile_places>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = tile_first(group);
    for (var i = i32(index); i < tile_places; i += tile_pixels) {
        let q = tile_place(first, i);
        let c = textureLoad(state, q, 0);
        let g = textureLoad(guide, q, 0);
        if ((params.flags & 2) != 0) {
            // First level: state holds (Y, R − G, B − G). If luminance was reduced,
            // guide holds its last level and the sum of the details it kept.
            let y = select(c.x, g.x + g.y, (params.flags & 4) != 0);
            places[i] = vec4f(y, c.yz, c.y);
            colours[i] = c.z;
        } else {
            places[i] = vec4f(g.xyz, c.x);
            colours[i] = c.y;
        }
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
    if ((params.flags & 1) != 0) { textureStore(next_guide, p, vec4f(m, 0.0)); }
    let s = variance(m);
    // a, b, c: the variance of differences between taps of Y, R − G and B − G; d, e: of the colour
    // differences' detail; per unit variance of each colour.
    let sy = params.range / max(dot(params.a.xyz, s), 1e-20);
    let sa = params.colour_range / max(dot(params.b.xyz, s), 1e-20);
    let sb = params.colour_range / max(dot(params.c.xyz, s), 1e-20);
    let centre = tile_tap(l, 2, 2);
    let g0 = places[centre].x;
    let c0 = vec2f(places[centre].w, colours[centre]);
    var acc = vec2f(0.0);
    var sum = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        for (var kx = 0; kx < 5; kx++) {
            let i = tile_tap(l, kx, ky);
            let t = places[i];
            let dg = g0 - t.x;
            let c = vec2f(t.w, colours[i]);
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
    let z = (detail.x * detail.x / va + detail.y * detail.y / vb) / 2.0;
    textureStore(output, p, vec4f(next.x, min(z, 60000.0), next.y, 0.0));
}
