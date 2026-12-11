// Level j of a sparse table: the greatest (or least) value over [x, x + 2ʲ) of each row, from
// level j − 1 (positions past the row's end repeat the last full window; queries never use them).

//! include "common"

struct Params {
    rect: vec4i,
    level: i32,
    grow: u32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var<storage, read_write> table: array<f32>;

@compute @workgroup_size(16, 16)
fn morph_level(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let width = params.rect.z;
    let plane = width * params.rect.w;
    let half = 1 << u32(params.level - 1);
    let below = (params.level - 1) * plane + texel.y * width;
    let a = table[below + texel.x];
    let b = table[below + min(texel.x + half, width - 1)];
    table[params.level * plane + texel.y * width + texel.x] = select(min(a, b), max(a, b), params.grow != 0u);
}
