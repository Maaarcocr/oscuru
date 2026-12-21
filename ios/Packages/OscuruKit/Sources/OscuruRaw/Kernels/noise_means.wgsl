// The two edge filters and the plain smoothing step read the same B3 means of their places' first
// three channels (`mean_source`), straight from the textures in the reference's order: each row's
// five taps at the spacing, then the five rows.

fn mean_of_five(a: vec3f, b: vec3f, c: vec3f, d: vec3f, e: vec3f) -> vec3f {
    return b3(0) * a + b3(1) * b + b3(2) * c + b3(3) * d + b3(4) * e;
}

fn local_mean(p: vec2i) -> vec3f {
    var rows: array<vec3f, 5>;
    for (var ky = 0; ky < 5; ky++) {
        rows[ky] = mean_of_five(mean_source(direct_at(p, 0, ky)), mean_source(direct_at(p, 1, ky)), mean_source(direct_at(p, 2, ky)),
                                mean_source(direct_at(p, 3, ky)), mean_source(direct_at(p, 4, ky)));
    }
    return mean_of_five(rows[0], rows[1], rows[2], rows[3], rows[4]);
}
