// The gain steps keep their own level in a register and share just its energy with the
// other pixels. Only the two extra rows and columns around the tile need more loads.
var<workgroup> energies: array<f32, tile_places>;

fn load_level(first: vec2i, l: vec2i, index: u32) -> vec4f {
    let centre = tile_tap(l, 2, 2);
    let here = textureLoad(level, tile_place(first, centre), 0);
    energies[centre] = here.y;
    let i = i32(index);
    if (i < 4 * tile_span) {
        // Two whole rows above and two below.
        let rim = select(i, i + tile_side * tile_span, i >= 2 * tile_span);
        energies[rim] = textureLoad(level, tile_place(first, rim), 0).y;
    } else if (i < 4 * tile_span + 4 * tile_side) {
        // Two places at each end of every remaining row.
        let q = i - 4 * tile_span;
        let rim = (q / 4 + 2) * tile_span + q % 4 + select(0, tile_side, q % 4 >= 2);
        energies[rim] = textureLoad(level, tile_place(first, rim), 0).y;
    }
    workgroupBarrier();
    return here;
}

// Sum the 5 × 5 neighbourhood in row-major order, as in the reference.
fn energy(l: vec2i) -> f32 {
    var e = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        let at = tile_tap(l, 0, ky);
        e += energies[at];
        e += energies[at + 1];
        e += energies[at + 2];
        e += energies[at + 3];
        e += energies[at + 4];
    }
    return e;
}

// energy(l) read straight from the level.
fn energy_direct(p: vec2i) -> f32 {
    var e = 0.0;
    for (var ky = 0; ky < 5; ky++) {
        e += textureLoad(level, direct_at(p, 0, ky), 0).y;
        e += textureLoad(level, direct_at(p, 1, ky), 0).y;
        e += textureLoad(level, direct_at(p, 2, ky), 0).y;
        e += textureLoad(level, direct_at(p, 3, ky), 0).y;
        e += textureLoad(level, direct_at(p, 4, ky), 0).y;
    }
    return e;
}
