// The picture's levels, second step: each block's rank among them all, as a stable sort would
// order them (equal values by position), from comparing it with every other a tile at a time; the
// values at the ranks each percentile lies between are kept. Exact, and the same however the
// blocks fall into workgroups.

//! include "common"

struct Params {
    // The blocks across, and how many there are.
    across: i32,
    count: i32,
    // The ranks kept, into `kept` texels 0 to 7: the 1st percentile's two, the 50th's, the 99.9th's,
    // then the frame white's 99th (from its own blocks, in a dispatch of their own); −1 for none.
    wanted: vec4i,
    more: vec4i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var values: texture_2d<f32>;
@group(0) @binding(2) var kept: texture_storage_2d<r32float, write>;

var<workgroup> tile: array<f32, 256>;

fn value_at(i: i32) -> f32 {
    return textureLoad(values, vec2i(i % params.across, i / params.across), 0).x;
}

@compute @workgroup_size(256)
fn levels_rank(@builtin(global_invocation_id) id: vec3u, @builtin(local_invocation_index) local: u32) {
    let i = i32(id.x);
    let n = params.count;
    var v = 0.0;
    if (i < n) { v = value_at(i); }
    var rank = 0;
    for (var start = 0; start < n; start += 256) {
        let j = start + i32(local);
        if (j < n) { tile[local] = value_at(j); }
        workgroupBarrier();
        let count = min(256, n - start);
        for (var k = 0; k < count; k++) {
            let u = tile[k];
            if (u < v || (u == v && start + k < i)) { rank++; }
        }
        workgroupBarrier();
    }
    if (i >= n) { return; }
    for (var t = 0; t < 4; t++) {
        if (rank == params.wanted[t]) { textureStore(kept, vec2i(t, 0), vec4f(v)); }
    }
    for (var t = 0; t < 4; t++) {
        if (rank == params.more[t]) { textureStore(kept, vec2i(4 + t, 0), vec4f(v)); }
    }
}
