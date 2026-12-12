// ReferenceRenderer.areaResample in one pass: output pixel i covers input [i · n / m, (i + 1) · n / m)
// each way, each input pixel weighted by its overlap. Each output pixel sums its input rows' sums
// along the row, as a pass of rows and then one of columns would, in the same order: the rows'
// sums are worked out where they are needed instead of kept in a texture between two passes.

//! include "common"

struct Params {
    rect: vec4i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

// Output column `i` of input row `row`: the input `n` pixels wide, the output `m`.
fn row_sum(i: i32, row: i32, n: i32, m: i32) -> vec4f {
    let scale = f32(n) / f32(m);
    let start = f32(i) * scale;
    let end = f32(i + 1) * scale;
    var sum = vec4f(0.0);
    var j = i32(floor(start));
    loop {
        if (!(f32(j) < end) || j >= n) { break; }
        let overlap = min(end, f32(j + 1)) - max(start, f32(j));
        if (overlap > 0.0) {
            sum += (overlap / scale) * textureLoad(source, vec2i(j, row), 0);
        }
        j++;
    }
    return sum;
}

// The output is `params.rect`'s size, the whole of it.
@compute @workgroup_size(16, 16)
fn area_resample(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let size = vec2i(textureDimensions(source));
    let out = params.rect.zw;
    // The full-screen picture often has exactly two source pixels per axis.
    // Each overlap is then one, and each tap has weight 1/2 in its pass.
    if (all(size == 2 * out)) {
        let p = 2 * texel;
        let top = 0.5 * textureLoad(source, p, 0) + 0.5 * textureLoad(source, p + vec2i(1, 0), 0);
        let bottom = 0.5 * textureLoad(source, p + vec2i(0, 1), 0) + 0.5 * textureLoad(source, p + vec2i(1, 1), 0);
        textureStore(output, texel, 0.5 * top + 0.5 * bottom);
        return;
    }
    let scale = f32(size.y) / f32(out.y);
    let start = f32(texel.y) * scale;
    let end = f32(texel.y + 1) * scale;
    var sum = vec4f(0.0);
    var j = i32(floor(start));
    loop {
        if (!(f32(j) < end) || j >= size.y) { break; }
        let overlap = min(end, f32(j + 1)) - max(start, f32(j));
        if (overlap > 0.0) {
            sum += (overlap / scale) * row_sum(texel.x, j, size.x, out.x);
        }
        j++;
    }
    textureStore(output, texel, sum);
}
