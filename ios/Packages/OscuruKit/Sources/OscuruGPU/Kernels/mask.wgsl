// A mask's weight at a pixel, exactly as ReferenceRenderer.weights and .area work it out
// (`//! include "mask"`). The kernel that includes this declares `data: array<u32>` (the plan),
// `mattes: array<f32>` (the platform's mattes, row by row) and `ranks: texture_2d<f32>` (the
// luminance ranks of the measured pictures on the coarse tier: 257 levels, the "current" one in
// row 0, the "original" one in row 1). Layouts are written by `RenderProgram`.
//
// A mask at `m`: [area count, invert, measure (0 current, 1 original), luminance (0 none, 1 of the
// luma, 2 of its rank), from, to, feather, has colour, hue, range, has depth, from, to, feather,
// coarse layer (or NONE), refine gain (0 for none), depth matte (or NONE), area offsets…].
// An area at `a`: [op (0 first, 1 add, 2 intersect, 3 subtract), kind (0 radial, 1 linear, 2 frame,
// 3 matte, 4 outline, 5 brush, 6 everything, 7 radial on the sensor, 8 linear on the sensor),
// invert, feather, then by kind: radial x, y, width, height, cos, sin, its profile over the
// normalised radius; linear from x, y, to x, y, its profile along the gradient; matte index (or
// NONE where the model found nothing: an empty area, written uninverted); outline count, points
// (x, y)…; brush size, segment count, segments (ax, ay, bx, by)…],
// positions in fractions of the frame. On the sensor: the geometry's offset, the orientation, the
// sensor's width and height in pixels, then radial x, y (fractions of the sensor) and the inverse
// of Camera Raw's ellipse (C⁻¹'s xx, xy, yy, in its pixels), its profile; linear from x, y, the
// gradient's x, y and its length squared, all in the sensor's pixels, its profile. A profile is
// [count, knots…, values…].

//! include "place"

// FittedModel.interp of the profile at `at`: piecewise linear through its knots, the ends held.
fn profile(at: u32, x: f32) -> f32 {
    let count = data[at];
    return interp(at + 1u, at + 1u + count, count, x);
}

// Camera Raw's measured radial falloff (FittedModel.radialMask) at normalised radius `r`, from the
// profile at `shape`: none past its last knot.
fn radial_falloff(shape: u32, r: f32) -> f32 {
    return select(profile(shape, r), 0.0, r > real(shape + data[shape]));
}

// Where pixel centre p of a grid of `grid` pixels lies on the sensor (fractions of it), for the
// area at `a` placed there (ReferenceRenderer.SensorFrame).
fn sensor_place(a: u32, p: vec2f, grid: vec2f) -> vec2f {
    return sensor_point(place(data[a + 4u], p.x / grid.x, p.y / grid.y), data[a + 5u]);
}

// ReferenceMatte.sample of matte `index` (its row in the matte table at `table`: offset, width, height).
fn matte_sample(table: u32, index: u32, u: f32, v: f32) -> f32 {
    let at = table + 3u * index;
    let offset = data[at];
    let width = i32(data[at + 1u]);
    let height = i32(data[at + 2u]);
    let x = clamp(u * f32(width) - 0.5, 0.0, f32(width - 1));
    let y = clamp(v * f32(height) - 0.5, 0.0, f32(height - 1));
    let x0 = i32(x);
    let y0 = i32(y);
    let x1 = min(x0 + 1, width - 1);
    let y1 = min(y0 + 1, height - 1);
    let fx = x - f32(x0);
    let fy = y - f32(y0);
    let top = mattes[offset + u32(y0 * width + x0)] * (1.0 - fx) + mattes[offset + u32(y0 * width + x1)] * fx;
    let bottom = mattes[offset + u32(y1 * width + x0)] * (1.0 - fx) + mattes[offset + u32(y1 * width + x1)] * fx;
    return top * (1.0 - fy) + bottom * fy;
}

// The complementary error function (Numerical Recipes' erfcc, relative error below 1.2e-7).
fn erfc_approx(x: f32) -> f32 {
    let z = abs(x);
    let t = 1.0 / (1.0 + 0.5 * z);
    let r = t * exp(-z * z - 1.26551223 + t * (1.00002368 + t * (0.37409196 + t * (0.09678418 + t * (-0.18628806 + t * (0.27886807
        + t * (-1.13520398 + t * (1.48851587 + t * (-0.82215223 + t * 0.17087277)))))))));
    if (x >= 0.0) { return r; }
    return 2.0 - r;
}

// A straight edge at signed distance `s` (inside positive), blurred by a Gaussian of σ.
fn soft_edge(s: f32, sigma: f32) -> f32 {
    return 0.5 * erfc_approx(-s / (sigma * 1.4142135623730951));
}

fn segment_distance(p: vec2f, a: vec2f, b: vec2f) -> f32 {
    let d = b - a;
    let length2 = d.x * d.x + d.y * d.y;
    var t = 0.0;
    if (length2 != 0.0) { t = clamp(((p.x - a.x) * d.x + (p.y - a.y) * d.y) / length2, 0.0, 1.0); }
    let q = p - (a + t * d);
    return sqrt(q.x * q.x + q.y * q.y);
}

fn point_at(at: u32, grid: vec2f) -> vec2f {
    return vec2f(real(at) * grid.x, real(at + 1u) * grid.y);
}

// One area's weight at pixel centre p of a grid of `grid` pixels.
fn area_value(a: u32, p: vec2f, grid: vec2f, table: u32) -> f32 {
    let feather = real(a + 3u);
    let long_edge = max(grid.x, grid.y);
    let sigma = max(0.5, feather * long_edge / 2.0);
    var value = 1.0;
    switch data[a + 1u] {
        case 0u: {
            let dx = p.x - real(a + 4u) * grid.x;
            let dy = p.y - real(a + 5u) * grid.y;
            let c = real(a + 8u);
            let s = real(a + 9u);
            let ex = (c * dx + s * dy) / (real(a + 6u) * grid.x / 2.0);
            let ey = (-s * dx + c * dy) / (real(a + 7u) * grid.y / 2.0);
            value = radial_falloff(a + 10u, sqrt(ex * ex + ey * ey));
        }
        case 1u: {
            // Camera Raw's measured profile along the gradient (FittedModel.linearMask), t 1 at `from`.
            let f = point_at(a + 4u, grid);
            let d = point_at(a + 6u, grid) - f;
            let length2 = d.x * d.x + d.y * d.y;
            value = profile(a + 8u, clamp(1.0 - ((p.x - f.x) * d.x + (p.y - f.y) * d.y) / length2, 0.0, 1.0));
        }
        case 2u: { value = 1.0; }
        case 3u: {
            let index = data[a + 4u];
            if (index == NONE) {
                value = 0.0;
            } else {
                value = matte_sample(table, index, p.x / grid.x, p.y / grid.y);
            }
        }
        case 4u: {
            let count = data[a + 4u];
            var inside = false;
            var nearest = 3.0e38;
            for (var i = 0u; i < count; i++) {
                let j = (i + 1u) % count;
                let pa = point_at(a + 5u + 2u * i, grid);
                let pb = point_at(a + 5u + 2u * j, grid);
                if ((pa.y > p.y) != (pb.y > p.y) && p.x < pa.x + (p.y - pa.y) * (pb.x - pa.x) / (pb.y - pa.y)) { inside = !inside; }
                nearest = min(nearest, segment_distance(p, pa, pb));
            }
            value = soft_edge(select(-nearest, nearest, inside), sigma);
        }
        case 5u: {
            let radius = real(a + 4u) * long_edge / 2.0;
            let count = data[a + 5u];
            var nearest = 3.0e38;
            for (var i = 0u; i < count; i++) {
                let at = a + 6u + 4u * i;
                nearest = min(nearest, segment_distance(p, point_at(at, grid), point_at(at + 2u, grid)));
            }
            value = soft_edge(radius - nearest, sigma);
        }
        case 7u: {
            // ReferenceRenderer.sensorArea: Camera Raw's ellipse in the sensor's pixels.
            let s = sensor_place(a, p, grid);
            let dx = (s.x - real(a + 8u)) * real(a + 6u);
            let dy = (s.y - real(a + 9u)) * real(a + 7u);
            let d2 = real(a + 10u) * dx * dx + 2.0 * real(a + 11u) * dx * dy + real(a + 12u) * dy * dy;
            value = radial_falloff(a + 13u, sqrt(max(0.0, d2)));
        }
        case 8u: {
            let s = sensor_place(a, p, grid);
            let along = (s.x * real(a + 6u) - real(a + 8u)) * real(a + 10u) + (s.y * real(a + 7u) - real(a + 9u)) * real(a + 11u);
            value = profile(a + 13u, clamp(1.0 - along / real(a + 12u), 0.0, 1.0));
        }
        default: { value = 1.0; }
    }
    if (data[a + 2u] != 0u) { value = 1.0 - value; }
    return value;
}

// ValueRange.weight.
fn band_weight(low: f32, high: f32, feather: f32, value: f32) -> f32 {
    let f = max(feather, 0.001);
    var w = 1.0;
    if (low > 0.0) { w *= smooth01(low - f, low + f, value); }
    if (high < 1.0) { w *= 1.0 - smooth01(high - f, high + f, value); }
    return w;
}

// ReferenceRenderer.rank: a luma's rank among the measured picture's (`row` of `ranks`), linear
// between levels.
fn luma_rank(luma: f32, row: u32) -> f32 {
    let x = clamp(luma * 256.0, 0.0, 256.0);
    let i = min(255, i32(x));
    let low = textureLoad(ranks, vec2i(i, i32(row)), 0).x;
    let high = textureLoad(ranks, vec2i(i + 1, i32(row)), 0).x;
    return low + (high - low) * (x - f32(i));
}

// ColorPipeline.rangeWeight of a measured colour (encoded Display P3); a ranked tone band is of
// the luma's rank.
fn range_weight(m: u32, c: vec3f) -> f32 {
    var w = 1.0;
    let luminance = data[m + 3u];
    if (luminance != 0u) {
        var value = luma_p3(c);
        if (luminance == 2u) { value = luma_rank(value, data[m + 2u]); }
        w *= band_weight(real(m + 4u), real(m + 5u), real(m + 6u), value);
    }
    if (data[m + 7u] != 0u) {
        let high = max(c.r, max(c.g, c.b));
        let chroma = high - min(c.r, min(c.g, c.b));
        w *= smooth01(0.03, 0.12, chroma);
        if (chroma > 0.0) {
            let difference = fmod_trunc(abs(pipeline_hue(c, high, chroma) - real(m + 8u)), 360.0);
            let distance = min(difference, 360.0 - difference);
            let half_range = real(m + 9u) / 2.0;
            w *= 1.0 - smooth01(half_range * 0.5, half_range * 1.25, distance);
        }
    }
    return w;
}

// ReferenceRenderer.weights at one pixel centre `p` of a `grid`-pixel grid, the measured colour
// there given when `measured` is true.
fn mask_value(m: u32, p: vec2f, grid: vec2f, colour: vec3f, measured: bool, table: u32) -> f32 {
    let count = data[m];
    var result = 0.0;
    for (var i = 0u; i < count; i++) {
        let a = data[m + 17u + i];
        let value = area_value(a, p, grid, table);
        switch data[a] {
            case 0u: { result = value; }
            case 1u: { result = max(result, value); }
            case 2u: { result = min(result, value); }
            default: { result = result * (1.0 - value); }
        }
    }
    if (data[m + 1u] != 0u) { result = 1.0 - result; }
    if ((data[m + 3u] != 0u || data[m + 7u] != 0u) && measured) { result *= range_weight(m, colour); }
    if (data[m + 10u] != 0u) {
        // Without a depth estimate nothing is at any distance: the mask is empty.
        let depth = data[m + 16u];
        if (depth == NONE) {
            result = 0.0;
        } else {
            result *= band_weight(real(m + 11u), real(m + 12u), real(m + 13u), matte_sample(table, depth, p.x / grid.x, p.y / grid.y));
        }
    }
    return clamp(result, 0.0, 1.0);
}
