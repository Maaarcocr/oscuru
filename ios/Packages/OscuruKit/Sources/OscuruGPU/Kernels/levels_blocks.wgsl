// The picture's levels, which Whites, Blacks and Contrast follow (ReferenceRenderer.imageLevels),
// first step: the sRGB-encoded ProPhoto luminance of the stage's coarse input through the tone
// curve, averaged in whole blocks of f × f pixels (FittedModel.imageLevels: about 64 blocks along
// the long edge). Then `levels_rank` and `levels_finish`.

//! include "common"
//! include "color"
//! include "program"

struct Params {
    // The blocks across and down, and their side in pixels.
    blocks: vec2i,
    side: i32,
    // The tone curve's table.
    curve: u32,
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
            let p = textureLoad(proxy, block * f + vec2i(x, y), 0).rgb;
            sum += srgb_encode(max(0.0, luminance(rgb_tone(p, params.curve))));
        }
    }
    textureStore(values, block, vec4f(sum / f32(f * f)));
}
