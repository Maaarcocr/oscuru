// ReferenceRenderer.areaResample, one direction per pass (rows, then columns): output pixel i
// covers input [i · n / m, (i + 1) · n / m), each input pixel weighted by its overlap.

//! include "common"

struct Params {
    rect: vec4i,
    // Lengths along the pass: the input's and the output's.
    input_size: i32,
    output_size: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba32float, write>;

fn area_sum(i: i32, across: i32, rows: bool) -> vec4f {
    let scale = f32(params.input_size) / f32(params.output_size);
    let start = f32(i) * scale;
    let end = f32(i + 1) * scale;
    var sum = vec4f(0.0);
    var j = i32(floor(start));
    loop {
        if (!(f32(j) < end) || j >= params.input_size) { break; }
        let overlap = min(end, f32(j + 1)) - max(start, f32(j));
        if (overlap > 0.0) {
            let at = select(vec2i(across, j), vec2i(j, across), rows);
            sum += (overlap / scale) * textureLoad(source, at, 0);
        }
        j++;
    }
    return sum;
}

@compute @workgroup_size(16, 16)
fn area_rows(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, area_sum(texel.x, texel.y, true));
}

@compute @workgroup_size(16, 16)
fn area_columns(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    textureStore(output, texel, area_sum(texel.y, texel.x, false));
}
