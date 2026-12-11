// ReferenceRenderer.morphology: the greatest (grow) or least value within a disc around each pixel,
// outside the picture not counting. Each row of the disc, half-width `widths[dy + reach]`, is two
// overlapping windows of the sparse table.

//! include "common"

struct Params {
    rect: vec4i,
    reach: i32,
    grow: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read> table: array<f32>;
@group(0) @binding(2) var<storage, read> widths: array<i32>;
@group(0) @binding(3) var output: texture_storage_2d<r32float, write>;

@compute @workgroup_size(16, 16)
fn morph_query(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let width = params.rect.z;
    let height = params.rect.w;
    let plane = width * height;
    let grow = params.grow != 0u;
    var best = table[texel.y * width + texel.x];
    for (var dy = -params.reach; dy <= params.reach; dy++) {
        let y = texel.y + dy;
        if (y < 0 || y >= height) { continue; }
        let half = widths[dy + params.reach];
        if (half < 0) { continue; }
        let left = max(0, texel.x - half);
        let right = min(width - 1, texel.x + half);
        let level = i32(firstLeadingBit(u32(right - left + 1)));
        let row = level * plane + y * width;
        let a = table[row + left];
        let b = table[row + right - (1 << u32(level)) + 1];
        best = select(min(best, min(a, b)), max(best, max(a, b)), grow);
    }
    textureStore(output, texel, vec4f(best));
}
