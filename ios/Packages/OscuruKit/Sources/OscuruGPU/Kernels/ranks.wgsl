// Where each luma lies among a measured picture's on the coarse tier (ReferenceRenderer.
// luminanceRanks): the share of its pixels whose luma is below each of 257 evenly spaced levels
// from 0 to 1, from its 256-bin histogram (bins of 1/256). Each pixel is shared linearly between
// the two bins whose centres it lies between, all in the end bin beyond the end centres, so a
// luma on a bin's edge counts the same in floats as in the reference's doubles.
//
// `rank_histogram` counts a band of the picture's rows per workgroup, into that workgroup's row of
// `written`, in 1/65536ths of a pixel (workgroup atomics are whole numbers: a pixel's share is
// within 2⁻¹⁷ of the reference's, and a band of `rows` × width ≤ 65535 pixels can't overflow);
// `rank_table` adds the bands up in order and accumulates them into one row of the ranks texture.
// The order is fixed, so the ranks are the same however the frame is drawn.

//! include "common"
//! include "color"

struct Params {
    // The measured picture's size.
    size: vec2i,
    // `rank_histogram`: the rows each workgroup counts. `rank_table`: how many bands there are.
    rows: i32,
    // `rank_table`: the row of the ranks texture it writes (0 current, 1 original).
    row: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
// The measured picture (`rank_histogram`), or each band's counts (`rank_table`).
@group(0) @binding(1) var source: texture_2d<f32>;
// Each band's counts (`rank_histogram`), or the ranks (`rank_table`).
@group(0) @binding(2) var written: texture_storage_2d<r32float, write>;

var<workgroup> bins: array<atomic<u32>, 256>;
var<workgroup> sums: array<f32, 256>;

@compute @workgroup_size(256)
fn rank_histogram(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_index) local: u32) {
    atomicStore(&bins[local], 0u);
    workgroupBarrier();
    let width = params.size.x;
    let first = i32(group.x) * params.rows;
    let count = (min(first + params.rows, params.size.y) - first) * width;
    for (var i = i32(local); i < count; i += 256) {
        let luma = luma_p3(textureLoad(source, vec2i(i % width, first + i / width), 0).rgb);
        // The bin centre at or below the luma, and how far it lies on to the next one.
        let s = clamp(luma * 256.0, 0.5, 255.5) - 0.5;
        let bin = min(u32(s), 255u);
        let share = u32(round((s - f32(bin)) * 65536.0));
        atomicAdd(&bins[bin], 65536u - share);
        if (share > 0u) { atomicAdd(&bins[min(bin + 1u, 255u)], share); }
    }
    workgroupBarrier();
    textureStore(written, vec2i(i32(local), i32(group.x)), vec4f(f32(atomicLoad(&bins[local]))));
}

@compute @workgroup_size(256)
fn rank_table(@builtin(local_invocation_index) local: u32) {
    var total = 0.0;
    for (var band = 0; band < params.rows; band++) { total += textureLoad(source, vec2i(i32(local), band), 0).x; }
    sums[local] = total;
    workgroupBarrier();
    // Each bin and those below it (Hillis and Steele's scan).
    for (var offset = 1u; offset < 256u; offset *= 2u) {
        var below = 0.0;
        if (local >= offset) { below = sums[local - offset]; }
        workgroupBarrier();
        sums[local] += below;
        workgroupBarrier();
    }
    let pixels = f32(params.size.x * params.size.y) * 65536.0;
    if (local == 0u) { textureStore(written, vec2i(0, params.row), vec4f(0.0)); }
    textureStore(written, vec2i(i32(local) + 1, params.row), vec4f(sums[local] / pixels));
}
