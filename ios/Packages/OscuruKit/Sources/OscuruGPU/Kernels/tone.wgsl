//! include "color"

const MIDDLE = -2.4739311883324122; // log₂ 0.18

fn shadow_peak(p: vec3f) -> f32 {
    return log2(max(max(p.r, p.g), max(p.b, 9.5367431640625e-7)));
}

fn shadow_flat_weight(spread: f32, headroom: f32) -> f32 {
    return smoothstep(3.75, 4.75, headroom) * (1.0 - smoothstep(0.25, 0.6, spread));
}

fn shadow_detail(mid: vec4f, spread: f32, base: f32, log_peak: f32) -> f32 {
    let key = 2.0 * mid.y - MIDDLE;
    let ordinary = 1.0 - smooth01(mid.y - 3.0, mid.y + 0.375, base);
    let x = -0.60 + 0.76 * spread + 0.58 * (key - base);
    let toe = 0.025 + 0.085 * spread + max(x, 0.0) + 0.175 * log(1.0 + exp(-abs(x) / 0.175));
    let lift = min(toe, 0.625 * max(0.0, -2.5 - log_peak));
    return smoothstep(-14.0, -10.0, log_peak) * clamp(lift - 1.5 * ordinary, 0.0, 3.0);
}

// X is the gain in stops before the dark toe. Y is the weight of the toe,
// which depends on the brightest channel as well as the local base light.
// settings are exposure, global highlights, global shadows and protection.
fn tone_gain(mid: vec4f, spread: f32, base: f32, settings: vec4f, highlights: f32, shadows: f32) -> vec2f {
    var delta = 0.0;
    var toe_weight = 0.0;
    // Invert the two midpoints from middles.select_byte.
    let p90 = (mid.x - 0.25 * MIDDLE) / 0.75 + 1.5;
    let key = 2.0 * mid.y - MIDDLE;
    let p99 = mid.w;
    // During global darkening mid.z is the strength at full Shadows.
    // A local edit can cancel it without changing the rest of the frame.
    let lowering = select(0.0, mid.z, settings.z < 0.0 && settings.y >= 0.0);
    let recovery = mid.z - lowering;
    var response = 1.5 * smooth01(mid.x - 2.0, mid.x + 5.0, base);
    if (settings.y < 0.0) {
        // A few very bright sources can move the response far past
        // the ordinary shoulder. Use the same guided base for both.
        let x = base - key - 1.3217;
        let rise = max(x, 0.0) + 0.458 * log(1.0 + exp(-abs(x) / 0.458));
        let distance = p99 - key;
        let bright = smoothstep(0.0, 7.25, distance) * smoothstep(-1.75, 0.0, p99);
        // On a very dark frame even p99 can be well below white.
        // Keep the sloping shoulder for sparse, widely separated lights.
        let sparse = smoothstep(5.25, 7.0, -key) * smoothstep(3.25, 4.5, distance);
        let weight = max(bright, sparse);
        if (highlights < 0.0) { response = mix(response, 0.0888 + 0.8017 * rise, weight); }
    }
    let protect = min(settings.w, max(-recovery, 0.0)) * smoothstep(2.0, 3.0, p90 - key);
    delta = recovery + protect * (1.0 - smoothstep(mid.x - 1.5, mid.x + 0.75, base));
    delta += highlights * response;
    let ordinary = 1.0 - smooth01(mid.y - 3.0, mid.y + 0.375, base);
    if (shadows < 0.0) {
        let anchor = key - 0.8108 + 0.634 * (p90 - key);
        let x = anchor - base;
        let extent = smoothstep(2.0, 4.0, p90 - key) * (1.0 - smoothstep(-0.15, 0.6, p90));
        let width = mix(0.691, 0.875, extent);
        let depth = max(x, 0.0) + width * log(1.0 + exp(-abs(x) / width));
        delta += shadows * (0.0277 + 0.4772 * depth);
        let amount = max(settings.z, shadows);
        delta += amount * lowering * (1.0 - smoothstep(key, key + 4.0, base));
    } else {
        delta += 1.5 * shadows * ordinary;
    }
    if (spread >= 0.0) {
        let exposure = settings.x;
        let backlit = smoothstep(-1.5, 0.5, p90 - exposure);
        let lift = 2.25 * (1.0 + 0.33 * min(settings.y, 0.0)) * (1.0 - smoothstep(-6.0, -0.1, base - exposure));
        let amount = max(0.0, min(settings.z, shadows));
        delta += amount * backlit * (lift - 1.5 * ordinary);
        // In low contrast, keep the shadow knee relative to the
        // scene as negative exposure darkens the midtones.
        if (exposure < 0.0 && amount > 0.0 && spread < 1.5) {
            let anchor = p90 - 1.75 - 0.25 * (key - exposure + 3.5);
            let x = anchor - base;
            let depth = max(x, 0.0) + 0.5 * log(1.0 + exp(-2.0 * abs(x)));
            let narrow = min(2.25, 0.125 + 0.5 * depth);
            let weight = smoothstep(0.0, 1.5, -exposure) * (1.0 - smoothstep(0.5, 1.5, spread));
            delta += amount * (1.0 - backlit) * weight * (narrow - 1.5 * ordinary);
        }
        // A local adjustment can cancel the extra lift, but cannot
        // apply the whole frame's metering to a purely local edit.
        let balance = max(0.0, min(settings.y, 0.0) + amount);
        if (balance > 0.0) {
            let dim = smoothstep(4.25, 5.75, exposure - key);
            let sparse = 1.0 - smoothstep(-1.75, -0.75, p90 - exposure);
            if (dim > 0.0 && spread > 1.5 && sparse > 0.0) {
                toe_weight = balance * dim * sparse * smoothstep(1.5, 2.25, spread);
            }
        }
    }
    return vec2f(delta, toe_weight);
}
