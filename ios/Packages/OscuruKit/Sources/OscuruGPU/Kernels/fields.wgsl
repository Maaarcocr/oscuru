// The fields worked out from a picture, pixel by pixel, for the kernels that make them on their own
// (extract.wgsl) and those that take them straight from the picture as they read it (blur.wgsl,
// box_terms.wgsl). Modes: 0 log₂ luminance (at least 2⁻²⁰); 1 the least and the greatest channel;
// 2 light above a threshold, max(0, Y − t) / max(0.001, 1 − t); 3 luminance; 4 Display P3 luma of
// encoded values; 5 (0, x), a mask as guided coefficients that change nothing; 6 the pixel as it is;
// 7 sRGB-encoded luminance and its square for the sharpening blur and edge mask.

//! include "color"

const AS_IS = 6u;

fn field_of(mode: u32, c: vec4f, threshold: f32) -> vec4f {
    switch mode {
        case 0u: { return vec4f(log_luminance(c.rgb)); }
        case 1u: { return vec4f(min(c.r, min(c.g, c.b)), max(c.r, max(c.g, c.b)), 0.0, 0.0); }
        case 2u: { return vec4f(max(0.0, luminance(c.rgb) - threshold) / max(0.001, 1.0 - threshold)); }
        case 3u: { return vec4f(luminance(c.rgb)); }
        case 4u: { return vec4f(luma_p3(c.rgb)); }
        case 5u: { return vec4f(0.0, c.x, 0.0, 0.0); }
        case 7u: {
            let e = srgb_encode(max(0.0, luminance(c.rgb)));
            return vec4f(e, e * e, 0.0, 0.0);
        }
        default: { return c; }
    }
}
