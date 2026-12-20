// The gain steps' energy: the level's detail energy summed over the 5 × 5 taps at the spacing, in
// row-major order as in the reference, read straight from the level.
fn energy(p: vec2i) -> f32 {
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
