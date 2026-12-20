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
//! raw "noise_means"
var<workgroup> colours: array<f32, tile_places>;

// Weighted colour differences and weight. As in the luminance pass, each row's
// five horizontal B3 coefficients are known at compile time.
fn tap(i: i32, centre: vec3f, k: vec3f, spatial: f32) -> vec3f {
    let c = vec3f(places[i].xw, colours[i]);
    let d = centre - c;
    let exponents = k * d * d;
    let w = spatial * exp(exponents.x + exponents.y + exponents.z);
    return vec3f(w * c.yz, w);
}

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
    let m = local_mean(index);
    let l = vec2i(lid.xy);
    let p = first + l * params.spacing;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    if ((params.flags & 1) != 0) { textureStore(next_guide, p, vec4f(m, 0.0)); }
    let s = variance(m);
    // a, b, c: the variance of differences between taps of Y, R − G and B − G; d, e: of the colour
    // differences' detail; per unit variance of each colour.
    let sy = params.range / max(dot(params.a.xyz, s), 1e-20);
    let sa = params.colour_range / max(dot(params.b.xyz, s), 1e-20);
    let sb = params.colour_range / max(dot(params.c.xyz, s), 1e-20);
    let centre = tile_tap(l, 2, 2);
    let c0 = vec3f(places[centre].xw, colours[centre]);
    let k = vec3f(sy, sa, sb);
    var sum = vec3f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let at = tile_tap(l, 0, ky);
        let row = b3(ky);
        sum += tap(at,     c0, k, row * b3(0));
        sum += tap(at + 1, c0, k, row * b3(1));
        sum += tap(at + 2, c0, k, row * b3(2));
        sum += tap(at + 3, c0, k, row * b3(3));
        sum += tap(at + 4, c0, k, row * b3(4));
    }
    let next = sum.xy / sum.z;
    let detail = c0.yz - next;
    // NoiseReductionPicture.reduceChroma: a noisy channel can pass for colour detail at low signal.
    let noise = max(s.x, max(s.y, s.z));
    let signal = max(m.x, 0.0);
    let factor = 1.0 + noise / max(signal * signal + noise, 1e-20);
    let va = max(dot(params.d.xyz, s), 1e-20) * factor;
    let vb = max(dot(params.e.xyz, s), 1e-20) * factor;
    let z = (detail.x * detail.x / va + detail.y * detail.y / vb) / 2.0;
    textureStore(output, p, vec4f(next.x, min(z, 60000.0), next.y, 0.0));
}

// The place's guide and colour differences (x, w and colours[] of the tile), as the tile loads them.
fn chroma_place(q: vec2i) -> vec4f {
    let c = textureLoad(state, q, 0);
    let g = textureLoad(guide, q, 0);
    if ((params.flags & 2) != 0) {
        let y = select(c.x, g.x + g.y, (params.flags & 4) != 0);
        return vec4f(y, c.yz, c.y);
    }
    return vec4f(g.xyz, c.x);
}

fn chroma_colour(q: vec2i) -> f32 {
    let c = textureLoad(state, q, 0);
    return select(c.y, c.z, (params.flags & 2) != 0);
}

fn mean_source(q: vec2i) -> vec3f { return chroma_place(q).xyz; }

fn tap_direct(q: vec2i, centre: vec3f, k: vec3f, spatial: f32) -> vec3f {
    let c = vec3f(chroma_place(q).xw, chroma_colour(q));
    let d = centre - c;
    let exponents = k * d * d;
    let w = spatial * exp(exponents.x + exponents.y + exponents.z);
    return vec3f(w * c.yz, w);
}

@compute @workgroup_size(16, 16)
fn direct(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u) {
    let p = direct_pixel(group, lid);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let m = local_mean_direct(p);
    if ((params.flags & 1) != 0) { textureStore(next_guide, p, vec4f(m, 0.0)); }
    let s = variance(m);
    let sy = params.range / max(dot(params.a.xyz, s), 1e-20);
    let sa = params.colour_range / max(dot(params.b.xyz, s), 1e-20);
    let sb = params.colour_range / max(dot(params.c.xyz, s), 1e-20);
    let c0 = vec3f(chroma_place(p).xw, chroma_colour(p));
    let k = vec3f(sy, sa, sb);
    var sum = vec3f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let row = b3(ky);
        sum += tap_direct(direct_at(p, 0, ky), c0, k, row * b3(0));
        sum += tap_direct(direct_at(p, 1, ky), c0, k, row * b3(1));
        sum += tap_direct(direct_at(p, 2, ky), c0, k, row * b3(2));
        sum += tap_direct(direct_at(p, 3, ky), c0, k, row * b3(3));
        sum += tap_direct(direct_at(p, 4, ky), c0, k, row * b3(4));
    }
    let next = sum.xy / sum.z;
    let detail = c0.yz - next;
    let noise = max(s.x, max(s.y, s.z));
    let signal = max(m.x, 0.0);
    let factor = 1.0 + noise / max(signal * signal + noise, 1e-20);
    let va = max(dot(params.d.xyz, s), 1e-20) * factor;
    let vb = max(dot(params.e.xyz, s), 1e-20) * factor;
    let z = (detail.x * detail.x / va + detail.y * detail.y / vb) / 2.0;
    textureStore(output, p, vec4f(next.x, min(z, 60000.0), next.y, 0.0));
}
