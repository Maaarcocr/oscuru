// Up to four masks over a rectangle of the frame, into one layer of the masks texture (four masks
// to a layer, one per channel). A mask worked out on the coarse tier comes back from its layer of
// `coarse_masks` (the guided filter's A and B): bilinearly when it only grows or shrinks, as
// A · luma + B of the full-size measured picture when it snaps to edges.

//! include "common"
//! include "color"
//! include "program"
//! include "mask"

struct Params {
    rect: vec4i,
    // Frame position of texel (0, 0), and the frame's size.
    origin: vec2i,
    frame: vec2i,
    // Word offset of the layer's mask offsets, how many there are, and the layer.
    masks: u32,
    count: u32,
    layer: u32,
    mattes: u32,
    // Which measured pictures are bound: 1 current, 2 original.
    measured: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read> data: array<u32>;
@group(0) @binding(2) var<storage, read> mattes: array<f32>;
@group(0) @binding(3) var measured_current: texture_2d<f32>;
@group(0) @binding(4) var measured_original: texture_2d<f32>;
@group(0) @binding(5) var coarse_masks: texture_2d_array<f32>;
@group(0) @binding(6) var output: texture_storage_2d_array<rgba16float, write>;
// The luminance ranks of the measured pictures on the coarse tier (see "mask").
@group(0) @binding(7) var ranks: texture_2d<f32>;

// `field_at` for a layer of `coarse_masks`.
fn coarse_at(layer: u32, p: vec2i) -> vec4f {
    let size = vec2i(textureDimensions(coarse_masks));
    let u = (f32(p.x) + 0.5) / f32(params.frame.x);
    let v = (f32(p.y) + 0.5) / f32(params.frame.y);
    let x = clamp(u * f32(size.x) - 0.5, 0.0, f32(size.x - 1));
    let y = clamp(v * f32(size.y) - 0.5, 0.0, f32(size.y - 1));
    let x0 = i32(x);
    let y0 = i32(y);
    let x1 = min(x0 + 1, size.x - 1);
    let y1 = min(y0 + 1, size.y - 1);
    let fx = x - f32(x0);
    let fy = y - f32(y0);
    let l = i32(layer);
    let top = textureLoad(coarse_masks, vec2i(x0, y0), l, 0) * (1.0 - fx) + textureLoad(coarse_masks, vec2i(x1, y0), l, 0) * fx;
    let bottom = textureLoad(coarse_masks, vec2i(x0, y1), l, 0) * (1.0 - fx) + textureLoad(coarse_masks, vec2i(x1, y1), l, 0) * fx;
    return top * (1.0 - fy) + bottom * fy;
}

@compute @workgroup_size(16, 16)
fn mask_compose(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let position = params.origin + texel;
    var out = vec4f(0.0);
    for (var s = 0u; s < params.count; s++) {
        let m = data[params.masks + s];
        let original = data[m + 2u] == 1u;
        let measured = (params.measured & select(1u, 2u, original)) != 0u;
        var colour = vec3f(0.0);
        if (measured) {
            if (original) {
                colour = textureLoad(measured_original, texel, 0).rgb;
            } else {
                colour = textureLoad(measured_current, texel, 0).rgb;
            }
        }
        let layer = data[m + 14u];
        var value: f32;
        if (layer == NONE) {
            let p = vec2f(f32(position.x) + 0.5, f32(position.y) + 0.5);
            value = mask_value(m, p, vec2f(params.frame), colour, measured, params.mattes);
        } else {
            let ab = coarse_at(layer, position);
            let gain = real(m + 15u);
            if (gain > 0.0) {
                let q = ab.x * luma_p3(colour) + ab.y;
                value = clamp(0.5 + (q - 0.5) * gain, 0.0, 1.0);
            } else {
                value = ab.y;
            }
        }
        out[s] = value;
    }
    textureStore(output, texel, i32(params.layer), out);
}
