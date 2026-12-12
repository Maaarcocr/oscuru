// Shared by the RAW developer's kernels (`//! raw "raw"`). Positions are pixels of the active area
// (the sensor's picture), or of a work area inside it whose origin a kernel is given.

// i mirrored about the edge pixels into 0 ..< n, as the CPU reference mirrors: a mirrored place
// keeps its parity, so a Bayer site keeps its colour. Clamped where one reflection is not enough.
fn mirror(i: i32, n: i32) -> i32 {
    // Reflect at zero first, then measure back from the last pixel on either side.
    let last = n - 1;
    return max(0, last - abs(abs(i) - last));
}

// The colour (0 red, 1 green, 2 blue) of photosite p of the active area: `pattern` holds the colour
// of each place of the 2 × 2 pattern, (y % 2) · 2 + x % 2.
fn colour_of(pattern: vec4i, p: vec2i) -> i32 {
    return pattern[(p.y & 1) * 2 + (p.x & 1)];
}

// The B3-spline's taps, 1 4 6 4 1 over 16.
fn b3(k: i32) -> f32 {
    switch k {
        case 0, 4: { return 0.0625; }
        case 1, 3: { return 0.25; }
        default: { return 0.375; }
    }
}

// The demosaic's curve (Demosaic.Curve): √(x + knee) − √knee, straight below zero.
fn forward(x: f32, curve: vec2f) -> f32 {
    if (x >= 0.0) { return sqrt(x + curve.x) - curve.y; }
    return x / (2.0 * curve.y);
}

fn inverse(y: f32, curve: vec2f) -> f32 {
    if (y >= 0.0) {
        let s = y + curve.y;
        return s * s - curve.x;
    }
    return y * 2.0 * curve.y;
}

// The sensor's noise at a local level given as luminance and colour differences (y, R − G, B − G):
// variance = scale · level + offset per colour (NoiseReduction.Model).
fn noise_variance(m: vec3f, scale: vec3f, offset: vec3f) -> vec3f {
    let g = m.x - (m.y + m.z) / 4.0;
    return scale * max(vec3f(m.y + g, g, m.z + g), vec3f(0.0)) + offset;
}
