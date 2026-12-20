// The coarse levels' correction (NoiseReduction.Correction, at a quarter of the active area's size)
// at one place of a picture at working scale w (NoiseReductionPicture.add, Catmull–Rom between
// the correction's blocks). Shared by the steps that add it (`//! raw "noise_coarse"`).

// NoiseReductionPicture.catmullRom: where block i of the whole picture at working scale w (its
// pixel i at w = 1) falls among the correction's blocks, in their units. In the active area's
// pixels from the first block's start, block i's centre is w i + (w − 1) / 2, and the correction's
// block k's is 4k + 1.5.
fn coarse_place(i: i32, w: i32) -> f32 {
    return (f32(w * i) + f32(w - 1) / 2.0 - 1.5) / 4.0;
}

// Catmull–Rom's weights for the four blocks around u.
fn catmull_rom(u: f32) -> vec4f {
    let t = u - floor(u);
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f((-t3 + 2.0 * t2 - t) / 2.0, (3.0 * t3 - 5.0 * t2 + 2.0) / 2.0, (-3.0 * t3 + 4.0 * t2 + t) / 2.0, (t3 - t2) / 2.0);
}

// The correction at block q of the whole picture at working scale w.
fn coarse_at(correction: texture_2d<f32>, q: vec2i, w: i32) -> vec3f {
    return coarse_from(correction, vec2f(coarse_place(q.x, w), coarse_place(q.y, w)));
}

// The same with the correction's values sampled `shift` from where the blocks' pixels are taken to
// be, in the picture's pixels (NoiseReduction.DemosaicColour.shifts).
fn coarse_shifted(correction: texture_2d<f32>, q: vec2i, w: i32, shift: vec2f) -> vec3f {
    return coarse_from(correction, vec2f(coarse_place(q.x, w), coarse_place(q.y, w)) - shift / 4.0);
}

// The correction at place u among its blocks.
fn coarse_from(correction: texture_2d<f32>, u: vec2f) -> vec3f {
    let size = vec2i(textureDimensions(correction));
    let first = vec2i(floor(u)) - 1;
    let wx = catmull_rom(u.x);
    let wy = catmull_rom(u.y);
    var sum = vec3f(0.0);
    for (var a = 0; a < 4; a++) {
        let y = clamp(first.y + a, 0, size.y - 1);
        var row = vec3f(0.0);
        for (var b = 0; b < 4; b++) {
            row += wx[b] * textureLoad(correction, vec2i(clamp(first.x + b, 0, size.x - 1), y), 0).xyz;
        }
        sum += wy[a] * row;
    }
    return sum;
}
