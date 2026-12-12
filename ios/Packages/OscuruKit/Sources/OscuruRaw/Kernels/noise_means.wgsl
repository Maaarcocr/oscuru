// The two edge filters read the same B3 means from their tile's first three channels.
// Adjacent outputs share four of five horizontal sums. Compute each row once, in the
// reference's tap order, before any invocations outside the picture leave the tile.
var<workgroup> mean_rows: array<vec3f, tile_span * tile_side>;

fn local_mean(index: u32) -> vec3f {
    workgroupBarrier();
    for (var i = i32(index); i < tile_span * tile_side; i += tile_pixels) {
        let at = i / tile_side * tile_span + i % tile_side;
        var row = vec3f(0.0);
        for (var k = 0; k < 5; k++) {
            row += b3(k) * places[at + k].xyz;
        }
        mean_rows[i] = row;
    }
    workgroupBarrier();
    var m = vec3f(0.0);
    for (var k = 0; k < 5; k++) {
        m += b3(k) * mean_rows[i32(index) + k * tile_side];
    }
    return m;
}
