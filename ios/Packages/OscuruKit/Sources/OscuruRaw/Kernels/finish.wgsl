// Stage 1's last step, over a work area's part of the developed image: list 3's gains (and, with
// lens corrections on, each colour's own warp, LensCorrection), the camera's colours to ProPhoto with
// the baseline exposure, the profile's gain table map, the crop, upright, and k × k blocks averaged
// (ReferenceRenderer.blockAverage), written into the target texture.

//! raw "raw"

struct Params {
    // The texels to write, in the development at scale 1 / k, and where the first goes in `output`.
    region: vec4i,
    destination: vec2i,
    // The developed image's size at scale 1 (upright, cropped).
    upright: vec2i,
    // The crop in the active area, and the work area there (the picture's texel (0, 0)).
    crop: vec4i,
    work: vec4i,
    k: i32,
    orientation: i32,
    // List 3's gains: how many, and how many of them come before the warp.
    ops: i32,
    before: i32,
    // Whether the warp is split here (lens corrections on and a warp in list 3).
    lens: i32,
    // The file's warp: kind (0 WarpRectilinear, 1 WarpRectilinear2, 2 WarpFisheye), reciprocal,
    // WarpRectilinear2's number of radial terms.
    warp_kind: i32,
    reciprocal: i32,
    terms: i32,
    // Per colour: whether its own warp is resampled here.
    residual: vec4i,
    // Balanced camera colours to ProPhoto, with the baseline exposure.
    matrix: mat3x3f,
    // The shared warp (LensCorrection.Rectilinear): centre x, y and radius; kr0…kr3; kt0, kt1.
    shared_centre: vec4f,
    shared_radial: vec4f,
    shared_tangential: vec4f,
    // The file's warp: its centre (pixels), the radius it normalizes by, and 1 / pixel aspect.
    warp: vec4f,
    // The profile's gain table map (GainTableMap.gain): (on, points down, points across, entries a
    // table); where its gains start in `values`, and whether a place first goes through the shared
    // warp (the file has one); spacing down, across, origin down, across; the input weights of R, G,
    // B and min; then max's, gamma, and the active area's width and height.
    gtm: vec4i,
    gtm_at: vec2i,
    gtm_frame: vec4f,
    gtm_weights: vec4f,
    gtm_more: vec4f,
    // At a noise reduction's working scale: (how, w, where the work area's first block starts in
    // its pixels, x and y). How 1: each pixel takes its block's mean as the reduction left it
    // (noise_end.wgsl, `spread`). How 2: each pixel keeps its own value plus its block's change in
    // a reduction carried from another development (`carried`, the whole picture's blocks), each
    // colour multiplied by `ratio`. How 3 (blocks larger than the development's own): each pixel
    // keeps its own value plus its block's change, the reduced mean (`blocks`) less the mean it
    // started from (`carried`, noise_start.wgsl).
    spread: vec4i,
    // Where the work area's first block starts in its pixels, in the whole picture's blocks (how 2).
    carried: vec4i,
    ratio: vec4f,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var picture: texture_2d<f32>;
// Per gain op, four: (kind 1 gain map or 2 radial vignette, first plane, planes, first value),
// its area (x, y, width, height), (row pitch, column pitch, points across, points down), (the map's
// planes, 0, 0, 0).
@group(0) @binding(2) var<storage, read> ops: array<vec4i>;
// The ops' numbers, then per colour 20 of the file's warp: kr0…kr14, kt0, kt1, valid radius.
@group(0) @binding(3) var<storage, read> values: array<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rgba16float, write>;
@group(0) @binding(5) var blocks: texture_2d<f32>;
@group(0) @binding(6) var carried: texture_2d<f32>;

// The work area's pixel q (from its corner) as the noise reduction leaves it.
fn source(q: vec2i) -> vec3f {
    let w = params.spread.y;
    switch params.spread.x {
        case 1: { return textureLoad(blocks, (q - params.spread.zw) / w, 0).rgb; }
        case 2: {
            let change = textureLoad(carried, (q - params.carried.xy) / w, 0).rgb;
            return textureLoad(picture, q, 0).rgb + change * params.ratio.rgb;
        }
        case 3: {
            let b = (q - params.spread.zw) / w;
            let s = textureLoad(carried, b, 0).xyz;
            let g = s.x - (s.y + s.z) / 4.0;
            return textureLoad(picture, q, 0).rgb + textureLoad(blocks, b, 0).rgb - vec3f(s.y + g, g, s.z + g);
        }
        default: { return textureLoad(picture, q, 0).rgb; }
    }
}

// RawDeveloper.oriented: where upright pixel u is in the stored (cropped) picture.
fn stored(u: vec2i) -> vec2i {
    let w = params.crop.z;
    let h = params.crop.w;
    switch params.orientation {
        case 2: { return vec2i(w - 1 - u.x, u.y); }
        case 3: { return vec2i(w - 1 - u.x, h - 1 - u.y); }
        case 4: { return vec2i(u.x, h - 1 - u.y); }
        case 5: { return vec2i(u.y, u.x); }
        case 6: { return vec2i(u.y, h - 1 - u.x); }
        case 7: { return vec2i(w - 1 - u.y, h - 1 - u.x); }
        case 8: { return vec2i(w - 1 - u.y, u.x); }
        default: { return u; }
    }
}

// GainMap.gain's index along one axis: (low, high, fraction).
fn map_index(position: f32, origin: f32, spacing: f32, points: i32) -> vec3f {
    var f = 0.0;
    if (spacing > 0.0) { f = (position - origin) / spacing; }
    if (f <= 0.0 || points == 1) { return vec3f(0.0); }
    let last = f32(points - 1);
    if (f >= last) { return vec3f(last, last, 0.0); }
    let low = floor(f);
    return vec3f(low, low + 1.0, f - low);
}

// Gain op `i`'s gain for colour c at place (x, y) (pixel indices of the active area). `pixel` is
// the pixel itself for a pointwise op (its area and pitch apply), or nothing for one taken at a
// place the shared warp brings there (only its planes apply).
fn op_gain(i: i32, x: f32, y: f32, c: i32, pointwise: bool, pixel: vec2i) -> f32 {
    let head = ops[4 * i];
    let area = ops[4 * i + 1];
    let grid = ops[4 * i + 2];
    let base = head.w;
    var g = 1.0;
    if (head.x == 1) {
        if (c < head.y || c >= head.y + head.z) { return 1.0; }
        if (pointwise) {
            let d = pixel - area.xy;
            if (any(d < vec2i(0)) || any(d >= area.zw) || d.y % grid.x != 0 || d.x % grid.y != 0) { return 1.0; }
        }
        // spacing across, down; origin across, down; the stage picture's width, height.
        let rows = map_index((y + 0.5) / values[base + 5], values[base + 3], values[base + 1], grid.w);
        let columns = map_index((x + 0.5) / values[base + 4], values[base + 2], values[base], grid.z);
        let planes = ops[4 * i + 3].x;
        let plane = min(c, planes - 1);
        let first = base + 6;
        let r0 = i32(rows.x) * grid.z;
        let r1 = i32(rows.y) * grid.z;
        let c0 = i32(columns.x);
        let c1 = i32(columns.y);
        let top = values[first + (r0 + c0) * planes + plane] * (1.0 - columns.z) + values[first + (r0 + c1) * planes + plane] * columns.z;
        let bottom = values[first + (r1 + c0) * planes + plane] * (1.0 - columns.z) + values[first + (r1 + c1) * planes + plane] * columns.z;
        g = top * (1.0 - rows.z) + bottom * rows.z;
    } else {
        // centre x, y, radius, 1 / pixel aspect, how many coefficients, then the coefficients.
        let dx = (x + 0.5 - values[base]) / values[base + 2];
        let dy = (y + 0.5 - values[base + 1]) * values[base + 3] / values[base + 2];
        let r2 = min(dx * dx + dy * dy, 1.0);
        var sum = 0.0;
        for (var k = i32(values[base + 4]) - 1; k >= 0; k--) { sum = r2 * (values[base + 5 + k] + sum); }
        g = 1.0 + sum;
    }
    return g;
}

fn gains(first: i32, last: i32, x: f32, y: f32, pointwise: bool, pixel: vec2i) -> vec3f {
    var g = vec3f(1.0);
    for (var i = first; i < last; i++) {
        g *= vec3f(op_gain(i, x, y, 0, pointwise, pixel), op_gain(i, x, y, 1, pointwise, pixel), op_gain(i, x, y, 2, pointwise, pixel));
    }
    return g;
}

// LensCorrection.Rectilinear.source and place.
fn shared_source(p: vec2f) -> vec2f {
    let centre = params.shared_centre.xy;
    let radius = params.shared_centre.z;
    let k = params.shared_radial;
    let t = params.shared_tangential;
    let n = (p - centre) / radius;
    let rr = min(dot(n, n), 1.0);
    let ratio = k.x + rr * (k.y + rr * (k.z + rr * k.w));
    let tx = 2.0 * t.x * n.x * n.y + t.y * (rr + 2.0 * n.x * n.x);
    let ty = 2.0 * t.y * n.x * n.y + t.x * (rr + 2.0 * n.y * n.y);
    return centre + radius * (n * ratio + vec2f(tx, ty));
}

fn place(q: vec2f) -> vec2f {
    let centre = params.shared_centre.xy;
    let radius = params.shared_centre.z;
    let k = params.shared_radial;
    let k0 = params.shared_tangential.x;
    let k1 = params.shared_tangential.y;
    var p = q;
    for (var i = 0; i < 12; i++) {
        let e = shared_source(p) - q;
        if (dot(e, e) < 1e-14) { break; }
        let n = (p - centre) / radius;
        let rr = dot(n, n);
        let ratio = k.x + rr * (k.y + rr * (k.z + rr * k.w));
        var slope = 0.0;
        if (rr < 1.0) { slope = k.y + rr * (2.0 * k.z + 3.0 * rr * k.w); }
        let a = ratio + 2.0 * slope * n.x * n.x + 2.0 * k0 * n.y + 6.0 * k1 * n.x;
        let b = 2.0 * slope * n.x * n.y + 2.0 * k0 * n.x + 2.0 * k1 * n.y;
        let d = ratio + 2.0 * slope * n.y * n.y + 6.0 * k0 * n.y + 2.0 * k1 * n.x;
        let det = a * d - b * b;
        if (abs(det) <= 1e-12) { break; }
        p -= vec2f(d * e.x - b * e.y, a * e.y - b * e.x) / det;
    }
    return p;
}

// LensWarp.source: where the corrected picture's place p takes colour c from.
fn warp_source(p: vec2f, c: i32) -> vec2f {
    let centre = params.warp.xy;
    let m = params.warp.z;
    let scale_v = params.warp.w;
    let d = p - centre;
    let nx = d.x / m;
    let ny = d.y / m * scale_v;
    let rr = min(nx * nx + ny * ny, 1.0);
    let base = c * 20;
    if (params.warp_kind == 2) {
        let r = sqrt(rr);
        if (r <= 0.0) { return centre; }
        let theta = atan(r);
        let t2 = theta * theta;
        let f = (values[base] * theta + values[base + 1] * theta * t2 + values[base + 2] * theta * t2 * t2 + values[base + 3] * theta * t2 * t2 * t2) / r;
        return centre + d * f;
    }
    var ratio: f32;
    if (params.warp_kind == 0) {
        ratio = values[base] + rr * (values[base + 1] + rr * (values[base + 2] + rr * values[base + 3]));
    } else {
        let clamped = clamp(sqrt(rr), values[base + 17], values[base + 18]);
        var f = 0.0;
        for (var power = params.terms - 1; power >= 0; power--) { f = f * clamped + values[base + power]; }
        ratio = f;
        if (params.reciprocal != 0) { ratio = select(1.0, 1.0 / f, f != 0.0); }
    }
    let kt0 = values[base + 15];
    let kt1 = values[base + 16];
    let tx = kt0 * 2.0 * nx * ny + kt1 * (rr + 2.0 * nx * nx);
    let ty = kt1 * 2.0 * nx * ny + kt0 * (rr + 2.0 * ny * ny);
    return centre + d * ratio + m * vec2f(tx, ty / scale_v);
}

// Catmull-Rom (Keys, a = −0.5) of colour c at place p of the active area, edges clamped to the work
// area, each tap with the gains that come before the warp.
fn keys(t: f32) -> vec4f {
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f(-0.5 * t3 + t2 - 0.5 * t, 1.5 * t3 - 2.5 * t2 + 1.0, -1.5 * t3 + 2.0 * t2 + 0.5 * t, 0.5 * t3 - 0.5 * t2);
}

fn resampled(p: vec2f, c: i32) -> f32 {
    let f = floor(p);
    let wx = keys(p.x - f.x);
    let wy = keys(p.y - f.y);
    let first = vec2i(f) - vec2i(1);
    var sum = 0.0;
    for (var j = 0; j < 4; j++) {
        let y = clamp(first.y + j, params.work.y, params.work.y + params.work.w - 1);
        var row = 0.0;
        for (var i = 0; i < 4; i++) {
            let x = clamp(first.x + i, params.work.x, params.work.x + params.work.z - 1);
            let q = vec2i(x, y);
            var v = source(q - params.work.xy)[c];
            if (params.before > 0) { v *= gains(0, params.before, f32(x), f32(y), true, q)[c]; }
            row += wx[i] * v;
        }
        sum += wy[j] * row;
    }
    return sum;
}

// One pixel of the developed image at scale 1, in balanced camera colours: pixel `a` of the active
// area, which the shared warp brings to `at` of the corrected picture.
fn developed(a: vec2i, at: vec2f) -> vec3f {
    let x = f32(a.x);
    let y = f32(a.y);
    var rgb = source(a - params.work.xy);
    if (params.lens == 0) {
        return rgb * gains(0, params.ops, x, y, true, a);
    }
    rgb *= gains(0, params.before, x, y, true, a);
    for (var c = 0; c < 3; c++) {
        if (params.residual[c] != 0) { rgb[c] = resampled(warp_source(at, c), c); }
    }
    return rgb * gains(params.before, params.ops, at.x, at.y, false, a);
}

// One of the gain table map's tables at grid point (x, y), looked up between entries w0 and w1.
fn table_entry(y: i32, x: i32, w0: i32, w1: i32, wf: f32) -> f32 {
    let first = params.gtm_at.x + (y * params.gtm.z + x) * params.gtm.w;
    let low = values[first + w0];
    return low + wf * (values[first + w1] - low);
}

// GainTableMap.gain: the gain for colour rgb (ProPhoto, baseline exposure applied) at place p of the
// corrected picture (pixel indices of the active area).
fn table_gain(rgb: vec3f, p: vec2f) -> f32 {
    let w = params.gtm_weights;
    var weight = w.x * rgb.r + w.y * rgb.g + w.z * rgb.b + w.w * min(rgb.r, min(rgb.g, rgb.b)) + params.gtm_more.x * max(rgb.r, max(rgb.g, rgb.b));
    weight = clamp(weight, 0.0, 1.0);
    if (params.gtm_more.y != 1.0 && weight > 0.0) { weight = pow(weight, params.gtm_more.y); }
    let n = params.gtm.w;
    let scaled = weight * f32(n);
    let w0 = min(i32(scaled), n - 1);
    let w1 = min(w0 + 1, n - 1);
    let wf = scaled - f32(w0);
    let u = (p.x + 0.5) / params.gtm_more.z;
    let v = (p.y + 0.5) / params.gtm_more.w;
    let xm = clamp((u - params.gtm_frame.w) / params.gtm_frame.y, 0.0, f32(params.gtm.z - 1));
    let ym = clamp((v - params.gtm_frame.z) / params.gtm_frame.x, 0.0, f32(params.gtm.y - 1));
    let x0 = i32(xm);
    let x1 = min(x0 + 1, params.gtm.z - 1);
    let y0 = i32(ym);
    let y1 = min(y0 + 1, params.gtm.y - 1);
    let xf = xm - f32(x0);
    let yf = ym - f32(y0);
    let top = mix(table_entry(y0, x0, w0, w1, wf), table_entry(y0, x1, w0, w1, wf), xf);
    let bottom = mix(table_entry(y1, x0, w0, w1, wf), table_entry(y1, x1, w0, w1, wf), xf);
    return mix(top, bottom, yf);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (local.x >= params.region.z || local.y >= params.region.w) { return; }
    let block = params.region.xy + local;
    let first = block * params.k;
    let last = min(first + vec2i(params.k), params.upright);
    let placed = params.lens != 0 || (params.gtm.x != 0 && params.gtm_at.y != 0);
    var sum = vec3f(0.0);
    for (var y = first.y; y < last.y; y++) {
        for (var x = first.x; x < last.x; x++) {
            let a = stored(vec2i(x, y)) + params.crop.xy;
            var at = vec2f(a);
            if (placed) { at = place(at); }
            var rgb = params.matrix * developed(a, at);
            if (params.gtm.x != 0) { rgb *= table_gain(rgb, at); }
            sum += rgb;
        }
    }
    let count = f32((last.x - first.x) * (last.y - first.y));
    textureStore(output, params.destination + local, vec4f(sum / count, 1.0));
}
