// Where a place on the output frame comes from: on the developed image through the plan's geometry,
// and on the sensor before stage 1 turned the photo upright (`//! include "place"`). The kernel that
// includes this includes "program" too.

// ReferenceRenderer.placeAndGain: (x, y) in fractions of the developed image and, when `gained`,
// the lens vignetting's gain (1 otherwise). The block at `g`: homography (9), has distortion,
// k0…k3, centre (2), has lens, lens radial (4), tangential (2), lens centre in pixels (2), its
// corner distance, source width and height, the corner's distance, block size k, block image width
// and height, cubic smoothing on each axis, vignette terms count, exponent, terms…
fn place_with(g: u32, u: f32, v: f32, gained: bool, lens: bool) -> vec3f {
    let w = real(g + 6u) * u + real(g + 7u) * v + real(g + 8u);
    if (w <= 1e-6) { return vec3f(-1.0, -1.0, 1.0); }
    var x = (real(g) * u + real(g + 1u) * v + real(g + 2u)) / w;
    var y = (real(g + 3u) * u + real(g + 4u) * v + real(g + 5u)) / w;
    if (x < -1.0 || x > 2.0 || y < -1.0 || y > 2.0) { return vec3f(x, y, 1.0); }
    let width = real(g + 26u);
    let height = real(g + 27u);
    let corner = real(g + 28u);
    let cx = real(g + 14u);
    let cy = real(g + 15u);
    let dx = (x - cx) * width;
    let dy = (y - cy) * height;
    let r2 = (dx * dx + dy * dy) / (corner * corner);
    var gain = 1.0;
    let terms = data[g + 34u];
    if (gained && terms > 0u) {
        var sum = 1.0;
        var power = r2;
        for (var j = 0u; j < terms; j++) {
            sum += real(g + 36u + j) * power;
            power *= r2;
        }
        gain = pow(max(sum, 1e-6), real(g + 35u));
    }
    if (data[g + 9u] != 0u) {
        // Hold the manual distortion at the corner outside the photograph.
        let t = min(1.0, r2);
        let factor = real(g + 10u) + real(g + 11u) * t + real(g + 12u) * t * t + real(g + 13u) * t * t * t;
        x = cx + (x - cx) * factor;
        y = cy + (y - cy) * factor;
    }
    if (lens && data[g + 16u] != 0u) {
        let lx = real(g + 23u);
        let ly = real(g + 24u);
        let m = real(g + 25u);
        let xn = (x * width - lx) / m;
        let yn = (y * height - ly) / m;
        let rr = xn * xn + yn * yn;
        let radial = real(g + 17u) + real(g + 18u) * rr + real(g + 19u) * rr * rr + real(g + 20u) * rr * rr * rr;
        let t0 = real(g + 21u);
        let t1 = real(g + 22u);
        let xs = xn * radial + 2.0 * t0 * xn * yn + t1 * (rr + 2.0 * xn * xn);
        let ys = yn * radial + 2.0 * t1 * xn * yn + t0 * (rr + 2.0 * yn * yn);
        x = (lx + xs * m) / width;
        y = (ly + ys * m) / height;
    }
    return vec3f(x, y, gain);
}

fn place_and_gain(g: u32, u: f32, v: f32) -> vec3f {
    return place_with(g, u, v, true, true);
}

// ReferenceRenderer.place.
fn place(g: u32, u: f32, v: f32) -> vec2f {
    return place_with(g, u, v, false, true).xy;
}

// RenderPlan.sensorPoint: where a place on the upright developed image (fractions from its
// top-left) is on the sensor, by the EXIF orientation stage 1 turned it by.
fn sensor_point(p: vec2f, orientation: u32) -> vec2f {
    switch orientation {
        case 2u: { return vec2f(1.0 - p.x, p.y); }
        case 3u: { return vec2f(1.0 - p.x, 1.0 - p.y); }
        case 4u: { return vec2f(p.x, 1.0 - p.y); }
        case 5u: { return vec2f(p.y, p.x); }
        case 6u: { return vec2f(p.y, 1.0 - p.x); }
        case 7u: { return vec2f(1.0 - p.y, 1.0 - p.x); }
        case 8u: { return vec2f(1.0 - p.y, p.x); }
        default: { return p; }
    }
}
