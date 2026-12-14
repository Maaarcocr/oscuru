// White balance and highlight reconstruction (Highlights.reconstruct) over a work area: every
// sample multiplied by its colour's balance, and every clipped one given a bounded estimate that
// agrees with what is known around it, against the colour the field says clipped areas there have.
// `mosaic` for Bayer pictures (the brightest estimate of the four 2 × 2 windows around a photosite),
// `pixels` for three-plane ones.

//! raw "raw"

struct Params {
    // The work area, in the active area.
    area: vec4i,
    // The active area's size.
    size: vec2i,
    // The field's cells, and its coarse blocks.
    cells: vec2i,
    coarse: vec2i,
    // The cell the fine sums' texel (0, 0) is.
    fine_origin: vec2i,
    planes: i32,
    // Whether any sample clipped: otherwise only the balance.
    clips: i32,
    pattern: vec4i,
    balance: vec4f,
    // log(1 / balance of red), log(1 / balance of blue), the neutral's weight, the coarse block's side.
    neutral: vec4f,
    // Highlights.tintCost.
    tint_cost: f32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var sensor: texture_2d<f32>;
@group(0) @binding(2) var<storage, read> clips: array<u32>;
@group(0) @binding(3) var fine: texture_2d<f32>;
@group(0) @binding(4) var coarse: texture_2d<f32>;
@group(0) @binding(5) var output: texture_storage_2d<{{FORMAT}}, write>;

fn is_clipped(p: vec2i, plane: i32) -> bool {
    let i = u32((p.y * params.size.x + p.x) * params.planes + plane);
    return ((clips[i >> 5u] >> (i & 31u)) & 1u) != 0u;
}

// The field's colour at a cell (R / G, 1, B / G, balanced): its fine and coarse sums (the coarse
// bilinear between block centres), with the neutral's vote.
fn ratio_at(cell: vec2i) -> vec3f {
    let k = params.neutral.w;
    let half = (k - 1.0) / 2.0;
    let last = vec2f(params.coarse - vec2i(1));
    let u = clamp((f32(cell.x) - half) / k, 0.0, last.x);
    let v = clamp((f32(cell.y) - half) / k, 0.0, last.y);
    let x0 = i32(u);
    let x1 = min(x0 + 1, params.coarse.x - 1);
    let fx = u - f32(x0);
    let y0 = i32(v);
    let y1 = min(y0 + 1, params.coarse.y - 1);
    let fy = v - f32(y0);
    let top = textureLoad(coarse, vec2i(x0, y0), 0).xyz * (1.0 - fx) + textureLoad(coarse, vec2i(x1, y0), 0).xyz * fx;
    let bottom = textureLoad(coarse, vec2i(x0, y1), 0).xyz * (1.0 - fx) + textureLoad(coarse, vec2i(x1, y1), 0).xyz * fx;
    let s = textureLoad(fine, cell - params.fine_origin, 0).xyz + top * (1.0 - fy) + bottom * fy;
    let w = params.neutral.z;
    let r = (s.x + w * params.neutral.x) / (s.z + w);
    let b = (s.y + w * params.neutral.y) / (s.z + w);
    return vec3f(exp(r) * params.balance.x, 1.0, exp(b) * params.balance.z);
}

// Highlights.chromaCost, free and leastChroma.
fn chroma_cost(y: vec3f) -> f32 {
    let tint = y.y - (y.x + y.z) / 2.0;
    let temperature = (y.x - y.z) / 2.0;
    return params.tint_cost * params.tint_cost * tint * tint + temperature * temperature;
}

fn free_value(c: i32, y: vec3f) -> f32 {
    if (c == 1) { return (y.x + y.z) / 2.0; }
    // At most one stop of green over the opposite primary, as in Highlights.free.
    let opposite = select(y.x, y.z, c == 0);
    let difference = min(y.y - opposite, 0.69314718);
    let k2 = params.tint_cost * params.tint_cost;
    return y.y + (k2 - 1.0) / (k2 + 1.0) * difference;
}

fn least_chroma(y: vec3f, clipped: vec3<bool>) -> vec3f {
    let count = i32(clipped.x) + i32(clipped.y) + i32(clipped.z);
    if (count == 0) { return y; }
    if (count == 3) { return vec3f(max(y.x, max(y.y, y.z))); }
    if (count == 1) {
        let c = select(select(2, 1, clipped.y), 0, clipped.x);
        var out = y;
        out[c] = max(y[c], free_value(c, y));
        return out;
    }
    // Two clipped: k is the known one, a and b the open ones in order.
    let k = select(select(2, 1, !clipped.y), 0, !clipped.x);
    let a = select(0, 1, k == 0);
    let b = select(2, 1, k == 2);
    if (y[k] >= y[a] && y[k] >= y[b]) {
        var out = y;
        out[a] = y[k];
        out[b] = y[k];
        return out;
    }
    var best = y;
    var best_cost = chroma_cost(y);
    for (var i = 0; i < 2; i++) {
        let moving = select(b, a, i == 0);
        var candidate = y;
        candidate[moving] = free_value(moving, y);
        if (candidate[moving] < y[moving]) { continue; }
        let cost = chroma_cost(candidate);
        if (cost < best_cost) {
            best = candidate;
            best_cost = cost;
        }
    }
    return best;
}

// Highlights.estimate: the least-chroma values, `values` exact where not clipped and lower bounds
// where clipped, against the field's `ratio`.
fn estimate(values: vec3f, clipped: vec3<bool>, ratio: vec3f) -> vec3f {
    let y = log(max(values, vec3f(1e-6)) / ratio);
    return exp(least_chroma(y, clipped)) * ratio;
}

fn balanced(p: vec2i) -> f32 {
    return textureLoad(sensor, p, 0).r * params.balance[colour_of(params.pattern, p)];
}

@compute @workgroup_size(16, 16)
fn mosaic(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (local.x >= params.area.z || local.y >= params.area.w) { return; }
    // Nearest active site of the same phase, including odd sensor extents.
    let i = params.area.xy + local;
    let last = params.size - 1;
    let p = clamp(i, i & vec2i(1), last - ((i ^ last) & vec2i(1)));
    let colour = colour_of(params.pattern, p);
    var value = balanced(p);
    if (params.clips != 0 && is_clipped(p, 0)) {
        // The field at this photosite, bilinear between cells (centres at 2i + 0.5).
        let last = vec2f(params.cells - vec2i(1));
        let u = clamp((f32(p.x) - 0.5) / 2.0, 0.0, last.x);
        let v = clamp((f32(p.y) - 0.5) / 2.0, 0.0, last.y);
        let x0 = i32(u);
        let x1 = min(x0 + 1, params.cells.x - 1);
        let fx = u - f32(x0);
        let y0 = i32(v);
        let y1 = min(y0 + 1, params.cells.y - 1);
        let fy = v - f32(y0);
        let top = ratio_at(vec2i(x0, y0)) * (1.0 - fx) + ratio_at(vec2i(x1, y0)) * fx;
        let bottom = ratio_at(vec2i(x0, y1)) * (1.0 - fx) + ratio_at(vec2i(x1, y1)) * fx;
        let ratio = top * (1.0 - fy) + bottom * fy;
        var best = value;
        for (var wy = p.y - 1; wy <= p.y; wy++) {
            if (wy < 0 || wy + 1 >= params.size.y) { continue; }
            for (var wx = p.x - 1; wx <= p.x; wx++) {
                if (wx < 0 || wx + 1 >= params.size.x) { continue; }
                var sum = vec3f(0.0);
                var count = vec3f(0.0);
                var flag = vec3<bool>(false);
                for (var dy = 0; dy < 2; dy++) {
                    for (var dx = 0; dx < 2; dx++) {
                        let s = vec2i(wx + dx, wy + dy);
                        let c = colour_of(params.pattern, s);
                        sum[c] += balanced(s);
                        count[c] += 1.0;
                        if (is_clipped(s, 0)) { flag[c] = true; }
                    }
                }
                best = max(best, estimate(sum / max(count, vec3f(1.0)), flag, ratio)[colour]);
            }
        }
        value = best;
    }
    textureStore(output, local, vec4f(value, 0.0, 0.0, 0.0));
}

@compute @workgroup_size(16, 16)
fn pixels(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (local.x >= params.area.z || local.y >= params.area.w) { return; }
    let p = params.area.xy + local;
    let values = textureLoad(sensor, p, 0).rgb * params.balance.xyz;
    var out = values;
    if (params.clips != 0) {
        let flag = vec3<bool>(is_clipped(p, 0), is_clipped(p, 1), is_clipped(p, 2));
        if (any(flag)) {
            out = select(values, max(values, estimate(values, flag, ratio_at(p))), flag);
        }
    }
    textureStore(output, local, vec4f(out, 0.0));
}
