// Luminance, one level: the edge-avoiding à trous step (5 × 5 B3 taps at the spacing, each weighted
// down by its difference from the centre against the noise that difference carries), then the
// detail's energy against the noise the level carries. The taps are read straight from the
// textures (workgroups of neighbouring pixels read neighbouring texels at any spacing). The
// noise is read from the level's local means K_{j+1}: the previous ones (K_j) smoothed at the
// spacing, from the same taps (as noise_smooth sums them); written on for the next level when it
// needs them (flags 1).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var state: texture_2d<f32>;
@group(0) @binding(2) var means: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<{{FORMAT}}, write>;
@group(0) @binding(4) var next_means: texture_storage_2d<{{FORMAT2}}, write>;
// The detail's energy, for the gain step (noise_keep.wgsl): one narrow value to read 25 times.
@group(0) @binding(5) var energy_out: texture_storage_2d<r32float, write>;

//! raw "noise_means"

fn mean_source(q: vec2i) -> vec3f { return textureLoad(means, q, 0).xyz; }

// Weighted luminance and weight. Keep the five taps of a row in order, with the
// horizontal B3 coefficients known at compile time.
fn tap(q: vec2i, centre: f32, k: f32, spatial: f32) -> vec2f {
    let c = textureLoad(state, q, 0).x;
    let d = centre - c;
    let w = spatial * exp(k * d * d);
    return vec2f(w * c, w);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let m = local_mean(p);
    if ((params.flags & 1) != 0) { textureStore(next_means, p, vec4f(m, 0.0)); }
    let s = variance(m);
    let range = max(dot(params.a.xyz, s), 1e-20);
    let detail_variance = max(dot(params.b.xyz, s), 1e-20);
    let k = params.range / range;
    let c0 = textureLoad(state, p, 0).x;
    var sum = vec2f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let row = b3(ky);
        sum += tap(direct_at(p, 0, ky), c0, k, row * b3(0));
        sum += tap(direct_at(p, 1, ky), c0, k, row * b3(1));
        sum += tap(direct_at(p, 2, ky), c0, k, row * b3(2));
        sum += tap(direct_at(p, 3, ky), c0, k, row * b3(3));
        sum += tap(direct_at(p, 4, ky), c0, k, row * b3(4));
    }
    let next = sum.x / sum.y;
    let detail = c0 - next;
    let z = detail * detail / detail_variance;
    textureStore(output, p, vec4f(next, min(z, 60000.0), 0.0, 0.0));
    textureStore(energy_out, p, vec4f(min(z, 60000.0), 0.0, 0.0, 0.0));
}
