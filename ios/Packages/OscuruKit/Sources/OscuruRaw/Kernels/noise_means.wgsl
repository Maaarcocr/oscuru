// The two edge filters and the plain smoothing step read the same B3 means from the
// tile's first three channels. The fourth is a separate signal in the edge filters.
// Adjacent outputs share four of five horizontal sums. Compute each row once, in the
// reference's tap order, before any invocations outside the picture leave the tile.
var<workgroup> mean_rows: array<vec3f, tile_span * tile_side>;

fn mean_of_five(a: vec3f, b: vec3f, c: vec3f, d: vec3f, e: vec3f) -> vec3f {
    return b3(0) * a + b3(1) * b + b3(2) * c + b3(3) * d + b3(4) * e;
}

fn local_mean(index: u32) -> vec3f {
    workgroupBarrier();
    for (var i = i32(index); i < tile_span * tile_side; i += tile_pixels) {
        let at = i / tile_side * tile_span + i % tile_side;
        mean_rows[i] = mean_of_five(places[at].xyz, places[at + 1].xyz, places[at + 2].xyz,
                                    places[at + 3].xyz, places[at + 4].xyz);
    }
    workgroupBarrier();
    let i = i32(index);
    return mean_of_five(mean_rows[i], mean_rows[i + tile_side], mean_rows[i + 2 * tile_side],
                        mean_rows[i + 3 * tile_side], mean_rows[i + 4 * tile_side]);
}

// local_mean read straight from the textures (`mean_source` is each kernel's place's xyz), in the
// same order: each row's five taps, then the five rows.
fn local_mean_direct(p: vec2i) -> vec3f {
    var rows: array<vec3f, 5>;
    for (var ky = 0; ky < 5; ky++) {
        rows[ky] = mean_of_five(mean_source(direct_at(p, 0, ky)), mean_source(direct_at(p, 1, ky)), mean_source(direct_at(p, 2, ky)),
                                mean_source(direct_at(p, 3, ky)), mean_source(direct_at(p, 4, ky)));
    }
    return mean_of_five(rows[0], rows[1], rows[2], rows[3], rows[4]);
}
