// Noise reduction, last: the coarse levels' correction added, and back to red, green and blue from
// the denoised luminance and colour differences.

//! raw "raw"
//! raw "noise_params"

// The luminance: the last luminance state (its level plus the details kept) when the luminance was
// reduced (flags bit 0), else the start (its first channel).
@group(0) @binding(1) var luma: texture_2d<f32>;
@group(0) @binding(2) var colours: texture_2d<f32>;
// What the coarse levels take away from the whole picture, at a quarter of its size
// (NoiseReduction.Correction: Y, R − G, B − G), when there is one (flags bit 1).
@group(0) @binding(3) var correction: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<rgba32float, write>;

// NoiseReductionPicture.catmullRom: where active-area pixel i falls among the correction's blocks
// (block k's centre is pixel 4k + 1.5), the first of the four blocks read and their weights.
fn catmull_rom(i: i32) -> vec4f {
    let u = (f32(i) - 1.5) / 4.0;
    let t = u - floor(u);
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f((-t3 + 2.0 * t2 - t) / 2.0, (3.0 * t3 - 5.0 * t2 + 2.0) / 2.0, (-3.0 * t3 + 4.0 * t2 + t) / 2.0, (t3 - t2) / 2.0);
}

fn corrected(p: vec2i) -> vec3f {
    let size = vec2i(textureDimensions(correction));
    let q = params.origin + p;
    let first = vec2i(floor((vec2f(q) - 1.5) / 4.0)) - 1;
    let wx = catmull_rom(q.x);
    let wy = catmull_rom(q.y);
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

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let l = textureLoad(luma, p, 0);
    var y = select(l.x, l.x + l.y, (params.flags & 1) != 0);
    // The colour differences' last levels and their kept details (zero when colour is not reduced).
    let c = textureLoad(colours, p, 0);
    var differences = c.xy + c.zw;
    if ((params.flags & 2) != 0) {
        let d = corrected(p);
        y += d.x;
        differences += d.yz;
    }
    let g = y - (differences.x + differences.y) / 4.0;
    textureStore(output, p, vec4f(differences.x + g, g, differences.y + g, 0.0));
}
