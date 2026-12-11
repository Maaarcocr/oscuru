// What a mask's preview shows: the finished photo with the mask painted red over it, as the
// Core Image engine painted it (red at 60% of the mask's weight, mixed in linear light).

//! include "common"
//! include "color"

struct Params {
    // Pixels to paint, in the picture's coordinates.
    rect: vec4i,
    // The masks texture's texel under picture texel (0, 0).
    mask_offset: vec2i,
    // The mask's layer and channel in the masks texture (mask m: layer m / 4, channel m % 4).
    layer: i32,
    channel: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
// Encoded 8-bit, in Display P3 or sRGB (both with the sRGB transfer function).
@group(0) @binding(1) var picture: texture_2d<f32>;
@group(0) @binding(2) var masks: texture_2d_array<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rgba8unorm, write>;

@compute @workgroup_size(16, 16)
fn paint(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let weight = clamp(textureLoad(masks, texel + params.mask_offset, params.layer, 0)[params.channel], 0.0, 1.0) * 0.6;
    let p = textureLoad(picture, texel, 0).rgb;
    let linear = vec3f(srgb_decode(p.r), srgb_decode(p.g), srgb_decode(p.b));
    let red = vec3f(1.0, srgb_decode(0.12), srgb_decode(0.08));
    let mixed = mix(linear, red, weight);
    textureStore(output, texel, vec4f(srgb_encode(mixed.r), srgb_encode(mixed.g), srgb_encode(mixed.b), 1.0));
}
