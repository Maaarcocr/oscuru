// A rectangle of an 8-bit picture packed into a buffer the processor maps: rows top first, four
// bytes to a pixel (RGBA) and no gaps between rows. What a copy into a readable buffer gives, but
// written by a kernel straight into memory the processor reads, where the device allows a buffer
// to be both (`GPU.hasMappableStorage`).

//! include "common"

struct Params {
    // The picture's pixels to pack.
    rect: vec4i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var picture: texture_2d<f32>;
@group(0) @binding(2) var<storage, read_write> packed: array<u32>;

@compute @workgroup_size(16, 16)
fn pack(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    // An 8-bit value v reads as v / 255, which packs back to v exactly.
    let color = textureLoad(picture, rect_pixel(id.xy, params.rect), 0);
    packed[id.y * u32(params.rect.z) + id.x] = pack4x8unorm(color);
}
