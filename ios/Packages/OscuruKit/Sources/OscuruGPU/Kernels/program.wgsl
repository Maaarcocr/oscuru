// A render's plan as data (`//! include "program"`): the kernel that includes this declares
// `data: array<u32>` (floats are stored as their bits). Layouts are written by `RenderProgram`.

fn real(i: u32) -> f32 {
    return bitcast<f32>(data[i]);
}

const NONE = 0xFFFFFFFFu;

// FittedModel.interp (numpy's): piecewise linear through `count` knots from word `knots` and their
// values from word `values`, the ends held.
fn interp(knots: u32, values: u32, count: u32, x: f32) -> f32 {
    if (x <= real(knots)) { return real(values); }
    if (x >= real(knots + count - 1u)) { return real(values + count - 1u); }
    var low = 0u;
    var high = count - 1u;
    while (high - low > 1u) {
        let middle = (low + high) / 2u;
        if (real(knots + middle) <= x) { low = middle; } else { high = middle; }
    }
    let slope = (real(values + high) - real(values + low)) / (real(knots + high) - real(knots + low));
    return slope * (x - real(knots + low)) + real(values + low);
}

// RenderPlan.Table at `t`: [encoding, a, b, count, values…]; encoding 0 linear(a…b), 1 log₂(a…b EV)
// with a linear toe, 2 gamma 1.8, 3 sRGB.
fn table_position(t: u32, x: f32) -> f32 {
    let last = f32(data[t + 3u] - 1u);
    switch data[t] {
        case 0u: {
            let low = real(t + 1u);
            let high = real(t + 2u);
            return (x - low) / (high - low) * last;
        }
        case 1u: {
            let min_ev = real(t + 1u);
            let max_ev = real(t + 2u);
            let toe = exp2(min_ev);
            if (x <= toe) { return x / toe; }
            return 1.0 + (log2(x) - min_ev) / (max_ev - min_ev) * (last - 1.0);
        }
        case 2u: { return pow(max(0.0, x), 1.0 / 1.8) * last; }
        default: { return srgb_encode(max(0.0, x)) * last; }
    }
}

// RenderPlan.Table.evaluate: linear interpolation in entry position, the ends held.
fn table_eval(t: u32, x: f32) -> f32 {
    let count = data[t + 3u];
    let position = clamp(table_position(t, x), 0.0, f32(count - 1u));
    let index = min(u32(position), count - 2u);
    let fraction = position - f32(index);
    return real(t + 4u + index) * (1.0 - fraction) + real(t + 5u + index) * fraction;
}

fn matrix_at(o: u32) -> mat3x3f {
    // Row-major in the data, so its columns are every third value.
    return mat3x3f(
        vec3f(real(o), real(o + 3u), real(o + 6u)),
        vec3f(real(o + 1u), real(o + 4u), real(o + 7u)),
        vec3f(real(o + 2u), real(o + 5u), real(o + 8u)));
}

// Hue-preserving response measured on colour ramps. The curve sees
// the two interior channel values. Clip the extrapolated endpoints
// before restoring the middle channel, so saturated colours hold hue.
fn curved_rgb(p: vec3f, t: u32) -> vec3f {
    let order = channel_order(p);
    let hi = p[order.x];
    let lo = p[order.z];
    if (hi <= lo) { return vec3f(table_eval(t, lo)); }
    let h = (p - vec3f(lo)) / (hi - lo);
    let f = h[order.y];
    let s = 0.5 * f * (1.0 - f);
    let a = s * (1.0 - f);
    let b = s * f;
    let left = table_eval(t, mix(lo,hi,a));
    let right = table_eval(t, mix(hi,lo,b));
    let dy = (right - left) / (1.0 - s);
    let l = clamp(left - a * dy, 0.0, 1.0);
    let r = clamp(right + b * dy, 0.0, 1.0);
    return mix(vec3f(l),vec3f(r),h);
}


// [scene, positive shoulder or NONE, display, has calibration, matrix...]
fn rendered_exposure(p: vec3f, o: u32) -> vec3f {
    if (o == NONE) { return p; }
    var light = curved_rgb(p, data[o]);
    if (data[o + 3u] != 0u) {
        light = clamp(matrix_at(o + 4u) * light, vec3f(0.0), vec3f(1.0));
    }
    let positive = data[o + 1u];
    if (positive != NONE) { light = rgb_tone(light, positive); }
    return curved_rgb(light, data[o + 2u]);
}

// ReferenceRenderer.rgbTone: the largest and smallest channels through the table, the middle one
// kept in proportion between them.
fn rgb_tone(p: vec3f, t: u32) -> vec3f {
    return base_tone(p, t, 0.0, 0.0);
}

fn base_tone(p: vec3f, t: u32, shoulder: f32, green_knee: f32) -> vec3f {
    let order = channel_order(p);
    let hi = order.x;
    let mid = order.y;
    let lo = order.z;
    var out = p;
    out[hi] = table_eval(t, p[hi]);
    out[lo] = table_eval(t, p[lo]);
    if (p[hi] == p[lo]) {
        out[mid] = out[hi];
    } else {
        out[mid] = out[lo] + (out[hi] - out[lo]) * (p[mid] - p[lo]) / (p[hi] - p[lo]);
        let warm = green_knee > 0.0 && p.r > p.g && p.g > p.b && p.b > 0.0;
        if (warm || (shoulder > 0.0 && p[hi] > 0.1)) {
            let independent = table_eval(t, p[mid]);
            if (shoulder > 0.0) {
                let weight = shoulder * smoothstep(0.1, 0.5, p[hi]);
                out[mid] = mix(out[mid], independent, weight);
            }
            if (warm) {
                let rise = max(0.0, independent - out[mid]);
                let weight = smoothstep(0.05, 0.20, p.b / p.r);
                out[mid] += weight * rise * rise / (rise + green_knee);
            }
        }
    }
    return out;
}

fn cube_corner(values: u32, n: u32, i: vec3u) -> vec3f {
    let at = values + ((i.z * n + i.y) * n + i.x) * 3u;
    return vec3f(real(at), real(at + 1u), real(at + 2u));
}

// RenderPlan.Cube at `c`: [size, input encoding, output encoding, values…] (RGB, red fastest);
// ReferenceRenderer.lookup: clamped, encoded, tetrahedral, decoded.
fn cube_lookup(c: u32, linear: vec3f) -> vec3f {
    let n = data[c];
    let input = data[c + 1u];
    let output = data[c + 2u];
    let values = c + 3u;
    let last = f32(n - 1u);
    let f = vec3f(
        encode_by(input, clamp(linear.r, 0.0, 1.0)) * last,
        encode_by(input, clamp(linear.g, 0.0, 1.0)) * last,
        encode_by(input, clamp(linear.b, 0.0, 1.0)) * last);
    let i = min(vec3u(f), vec3u(n - 2u));
    let fraction = f - vec3f(i);
    // From corner 000 to 111 along the axes in decreasing order of their fractions.
    let order = channel_order(fraction);
    var at = vec3u(0u);
    var previous = cube_corner(values, n, i);
    var out = previous;
    for (var step = 0u; step < 3u; step++) {
        let axis = order[step];
        at[axis] = 1u;
        let next = cube_corner(values, n, i + at);
        out += fraction[axis] * (next - previous);
        previous = next;
    }
    return vec3f(decode_by(output, max(0.0, out.r)), decode_by(output, max(0.0, out.g)), decode_by(output, max(0.0, out.b)));
}

// RenderPlan.HueSatMap at `m`: [hue nodes, saturation nodes, hue shifts…, log saturations…,
// log values…]; FittedModel.hueSatMap.
fn hue_sat_map(p: vec3f, m: u32) -> vec3f {
    let hsv = fitted_hsv(p);
    let hues = data[m];
    let sats = data[m + 1u];
    let nodes = hues * sats;
    let fh = fmod_floor(hsv.x, 360.0) / 360.0 * f32(hues);
    let fl = floor(fh);
    let i0 = u32(fmod_floor(fl, f32(hues)));
    let a = fh - fl;
    let fs = clamp(hsv.y, 0.0, 1.0) * f32(sats - 1u);
    let j0 = u32(clamp(floor(fs), 0.0, f32(sats - 2u)));
    let b = fs - f32(j0);
    var acc = vec3f(0.0);
    for (var di = 0u; di < 2u; di++) {
        let wa = select(a, 1.0 - a, di == 0u);
        for (var dj = 0u; dj < 2u; dj++) {
            let wb = select(b, 1.0 - b, dj == 0u);
            let node = m + 2u + ((i0 + di) % hues) * sats + j0 + dj;
            acc += wa * wb * vec3f(real(node), real(node + nodes), real(node + 2u * nodes));
        }
    }
    return fitted_rgb(hsv.x + acc.x, clamp(hsv.y * exp(acc.y), 0.0, 1.0), hsv.z * exp(acc.z));
}
