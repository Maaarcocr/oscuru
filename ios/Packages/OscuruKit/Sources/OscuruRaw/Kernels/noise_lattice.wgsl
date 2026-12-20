// Bringing a level made on a lattice (every m-th pixel and the last: NoiseReductionPicture.Lattice)
// to every pixel. Along an axis pixel i is k = i / m places in and t = (i mod m) / m of the way to
// the next.

// A lattice's values at pixel p linearly between the places around it (Lattice.everywhere): places
// k and min(k + 1, count − 1), the top row first.
fn between(values: texture_2d<f32>, p: vec2i, m: i32, count: vec2i) -> vec4f {
    let k = min(p / m, count - 1);
    let t = vec2f(p % m) / f32(m);
    let k1 = min(k + 1, count - 1);
    let s00 = textureLoad(values, k, 0);
    let s10 = textureLoad(values, vec2i(k1.x, k.y), 0);
    let s01 = textureLoad(values, vec2i(k.x, k1.y), 0);
    let s11 = textureLoad(values, k1, 0);
    let top = s00 + t.x * (s10 - s00);
    let bottom = s01 + t.x * (s11 - s01);
    return top + t.y * (bottom - top);
}

// Catmull–Rom's weights for the four places around a pixel t of the way from its place
// (Lattice.around): on a place, that place alone.
fn around(t: f32) -> vec4f {
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f((-t3 + 2.0 * t2 - t) / 2.0, (3.0 * t3 - 5.0 * t2 + 2.0) / 2.0, (-3.0 * t3 + 4.0 * t2 + t) / 2.0, (t3 - t2) / 2.0);
}
