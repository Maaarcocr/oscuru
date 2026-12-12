// A processed file has no sensor noise profile. Smooth small variations in
// luminance and chroma separately, reducing weights across edges in either.
//! include "common"

struct Params {
    rect: vec4i,
    offset: vec2i,
    amount: vec2f,
    // Luminance detail, contrast, colour detail, colour smoothness.
    controls: vec4f,
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn denoise(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, p.rect)) { return; }
    let pos = p.offset + vec2i(id.xy);
    let centre = textureLoad(source, pos, 0).rgb;
    let luma = vec3f(0.28804, 0.71187, 0.00009); // ProPhoto Y
    let amount = clamp(p.amount, vec2f(0.0), vec2f(1.0));
    let controls = clamp(p.controls, vec4f(0.0), vec4f(1.0));
    let range = (0.008 + 0.06 * amount) * (1.5 - controls.xz);
    let inv = 1.0 / (range * range);
    var total = vec2f(0.0);
    var brightness = 0.0;
    var colour = vec3f(0.0);
    for (var y = -2; y <= 2; y++) {
        for (var x = -2; x <= 2; x++) {
            let delta = load_clamped(source, pos + vec2i(x, y)).rgb - centre;
            let dy = dot(delta, luma);
            let dc = delta - vec3f(dy);
            let distance = f32(x*x + y*y);
            let spatial = distance * vec2f(0.6 + controls.y, 1.0 - 0.8 * controls.w);
            let edge = vec2f(dy * dy, dot(dc, dc) / 3.0) * inv;
            let weight = exp2(-spatial - edge - 0.25 * edge.yx);
            total += weight;
            brightness += weight.x * dy;
            colour += weight.y * dc;
        }
    }
    let correction = vec3f(brightness * amount.x / total.x) + colour * (amount.y / total.y);
    textureStore(output, rect_pixel(id.xy, p.rect), vec4f(centre + correction, 1.0));
}
