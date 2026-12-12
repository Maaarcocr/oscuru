// The highlight field's Gaussian (ReferenceRenderer.blur), along rows or down columns, over part of
// a grid whose edges clamp: what it reads is clamped to the whole grid first, so a part blurs as
// the whole would wherever its source holds the places read.

struct Params {
    // The whole grid.
    grid: vec2i,
    // Where the source's texel (0, 0) is in the grid.
    source: vec2i,
    // What is written: its first place in the grid, and its size.
    origin: vec2i,
    size: vec2i,
    // The taps on each side.
    reach: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var<storage, read> weights: array<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn rows(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (any(local >= params.size)) { return; }
    let p = params.origin + local;
    var sum = vec4f(0.0);
    for (var k = -params.reach; k <= params.reach; k++) {
        let x = clamp(p.x + k, 0, params.grid.x - 1);
        sum += weights[k + params.reach] * textureLoad(source, vec2i(x, p.y) - params.source, 0);
    }
    textureStore(output, local, sum);
}

@compute @workgroup_size(16, 16)
fn columns(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (any(local >= params.size)) { return; }
    let p = params.origin + local;
    var sum = vec4f(0.0);
    for (var k = -params.reach; k <= params.reach; k++) {
        let y = clamp(p.y + k, 0, params.grid.y - 1);
        sum += weights[k + params.reach] * textureLoad(source, vec2i(p.x, y) - params.source, 0);
    }
    textureStore(output, local, sum);
}
