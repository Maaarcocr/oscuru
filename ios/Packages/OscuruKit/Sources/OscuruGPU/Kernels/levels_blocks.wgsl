// The picture's levels, which Whites, Blacks and Contrast follow (ReferenceRenderer.pictureLevels),
// first step: the sRGB-encoded ProPhoto luminance, clipped to 0…1, of the framed picture on the
// coarse tier through exposure's global gain and the base tone curve, averaged in whole blocks of
// f × f pixels (FittedModel.imageLevels: about 64 blocks along the long edge). Then `levels_rank`
// and `levels_finish`. With `white`, the frame's white instead (ReferenceRenderer.frameWhite): log2
// of the blocks' mean luminance in scene light, before the curve (each pixel's at least 10⁻¹²), on
// blocks of `ReferenceRenderer.whiteBlock`.

//! include "common"
//! include "color"
//! include "program"

struct Params {
    // The blocks across and down, and their side in pixels.
    blocks: vec2i,
    side: i32,
    // The base tone curve's table.
    curve: u32,
    // Global exposure and the response for an already processed photo.
    gain: f32,
    rendered: u32,
    // 1 for the frame's white.
    white: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read> data: array<u32>;
@group(0) @binding(2) var proxy: texture_2d<f32>;
@group(0) @binding(3) var values: texture_storage_2d<r32float, write>;

@compute @workgroup_size(16, 16)
fn levels_blocks(@builtin(global_invocation_id) id: vec3u) {
    let block = vec2i(id.xy);
    if (block.x >= params.blocks.x || block.y >= params.blocks.y) { return; }
    let f = params.side;
    var sum = 0.0;
    for (var y = 0; y < f; y++) {
        for (var x = 0; x < f; x++) {
            let source = textureLoad(proxy, block * f + vec2i(x, y), 0).rgb;
            let p = rendered_exposure(source, params.rendered) * params.gain;
            if (params.white != 0u) {
                sum += max(1e-12, luminance(p));
            } else {
                sum += min(1.0, srgb_encode(max(0.0, luminance(rgb_tone(p, params.curve)))));
            }
        }
    }
    if (params.white != 0u) {
        textureStore(values, block, vec4f(log2(max(1e-12, sum / f32(f * f)))));
        return;
    }
    textureStore(values, block, vec4f(sum / f32(f * f)));
}
