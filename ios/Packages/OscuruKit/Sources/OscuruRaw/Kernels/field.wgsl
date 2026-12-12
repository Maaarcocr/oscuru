// Highlights.fieldSums, first step: each cell's vote for the colour of clipped areas near it,
// (w · log(R / G), w · log(B / G), w), from the sensor's samples before the white balance. A cell is
// a Bayer picture's 2 × 2 quad, or a three-plane picture's pixel. Cells beside a clipped cell, much
// darker than the clip, or at an edge (greens that differ) vote little or not at all.
// `votes` writes the cells of a region; `blocks` the means of blocks of cells (the coarse field's
// start, edge blocks over the cells they hold).

//! raw "raw"

struct Params {
    // All the cells, and the active area's size.
    cells: vec2i,
    size: vec2i,
    pattern: vec4i,
    // Each colour's clip level before the balance.
    levels: vec4f,
    // Highlights.gate (lower, upper), closenessPower, edgeContrast.
    gate: vec4f,
    // What is written: its first cell (or block) and how many, across and down.
    origin: vec2i,
    extent: vec2i,
    // The green's white balance: the greens' contrast is measured balanced, as the reference does.
    green_balance: f32,
    planes: i32,
    // The side of a block, in cells.
    block: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var sensor: texture_2d<f32>;
@group(0) @binding(2) var<storage, read> clips: array<u32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba32float, write>;

fn is_clipped(p: vec2i, plane: i32) -> bool {
    let i = u32((p.y * params.size.x + p.x) * params.planes + plane);
    return ((clips[i >> 5u] >> (i & 31u)) & 1u) != 0u;
}

fn cell_clipped(cell: vec2i) -> bool {
    if (params.planes == 1) {
        return is_clipped(2 * cell, 0) || is_clipped(2 * cell + vec2i(1, 0), 0) || is_clipped(2 * cell + vec2i(0, 1), 0)
            || is_clipped(2 * cell + vec2i(1, 1), 0);
    }
    return is_clipped(cell, 0) || is_clipped(cell, 1) || is_clipped(cell, 2);
}

fn vote(cell: vec2i) -> vec4f {
    var raw: vec3f;
    var contrast = 0.0;
    if (params.planes == 1) {
        var sum = vec3f(0.0);
        var count = vec3f(0.0);
        var greens = vec2f(0.0);
        var found = 0;
        for (var dy = 0; dy < 2; dy++) {
            for (var dx = 0; dx < 2; dx++) {
                let p = 2 * cell + vec2i(dx, dy);
                let c = colour_of(params.pattern, p);
                let v = textureLoad(sensor, p, 0).r;
                sum[c] += v;
                count[c] += 1.0;
                if (c == 1 && found < 2) {
                    greens[found] = v * params.green_balance;
                    found++;
                }
            }
        }
        raw = sum / max(count, vec3f(1.0));
        if (found == 2) { contrast = abs(greens.x - greens.y) / max(greens.x + greens.y, 1e-6); }
    } else {
        raw = textureLoad(sensor, cell, 0).rgb;
    }
    if (min(raw.x, min(raw.y, raw.z)) <= 0.005) { return vec4f(0.0); }
    let closeness = min(max(raw.x / params.levels.x, max(raw.y / params.levels.y, raw.z / params.levels.z)), 1.0);
    // Cells below the gate have zero weight regardless of their neighbours.
    if (closeness <= params.gate.x) { return vec4f(0.0); }
    for (var dy = -1; dy <= 1; dy++) {
        for (var dx = -1; dx <= 1; dx++) {
            let n = cell + vec2i(dx, dy);
            if (all(n >= vec2i(0)) && all(n < params.cells) && cell_clipped(n)) { return vec4f(0.0); }
        }
    }
    let t = clamp((closeness - params.gate.x) / (params.gate.y - params.gate.x), 0.0, 1.0);
    let gated = t * t * (3.0 - 2.0 * t);
    let edge = contrast / params.gate.w;
    let weight = pow(closeness, params.gate.z) * gated / (1.0 + edge * edge);
    if (weight <= 0.0) { return vec4f(0.0); }
    return vec4f(weight * log(raw.x / raw.y), weight * log(raw.z / raw.y), weight, 0.0);
}

@compute @workgroup_size(16, 16)
fn votes(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (any(local >= params.extent)) { return; }
    textureStore(output, local, vote(params.origin + local));
}

@compute @workgroup_size(16, 16)
fn blocks(@builtin(global_invocation_id) id: vec3u) {
    let b = vec2i(id.xy);
    if (any(b >= params.extent)) { return; }
    let first = b * params.block;
    let last = min(first + vec2i(params.block), params.cells);
    var sum = vec4f(0.0);
    for (var y = first.y; y < last.y; y++) {
        for (var x = first.x; x < last.x; x++) { sum += vote(vec2i(x, y)); }
    }
    textureStore(output, b, sum / f32((last.x - first.x) * (last.y - first.y)));
}
