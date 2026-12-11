// A made-up photo, worked out where it is developed: scene-linear ProPhoto RGB with a sky, a sun
// far above white, clouds, a skyline with hard edges, textured ground at every scale, a face-like
// patch and saturated colours. For timing the renderer on pictures of any size without decoding
// or uploading one (PatternSource). Each output texel is the mean of the scale-1 pixels of its
// k × k block, as a source's development at scale 1 / k is.

//! include "common"

struct Params {
    // Output texels to work out.
    rect: vec4i,
    // Block position of output texel (0, 0).
    origin: vec2i,
    // The scale-1 picture's size.
    size: vec2i,
    k: i32,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var output: texture_storage_2d<{{FORMAT}}, write>;

fn hash(p: vec2u) -> f32 {
    var h = p.x * 0x8da6b343u ^ p.y * 0xd8163841u;
    h = (h ^ (h >> 16u)) * 0x7feb352du;
    h = (h ^ (h >> 15u)) * 0x846ca68bu;
    h = h ^ (h >> 16u);
    return f32(h) / 4294967295.0;
}

// Smooth noise on a lattice `cell` scale-1 pixels apart.
fn noise(p: vec2f, cell: f32, seed: u32) -> f32 {
    let q = p / cell;
    let i = vec2u(vec2i(floor(q)) + vec2i(4096));
    let f = fract(q);
    let s = f * f * (3.0 - 2.0 * f);
    let a = hash(i + vec2u(seed, 0u));
    let b = hash(i + vec2u(seed + 1u, 0u));
    let c = hash(i + vec2u(seed, 1u));
    let d = hash(i + vec2u(seed + 1u, 1u));
    return mix(mix(a, b, s.x), mix(c, d, s.x), s.y);
}

// The scene at a scale-1 pixel.
fn scene(pixel: vec2i) -> vec3f {
    let size = vec2f(params.size);
    let p = vec2f(pixel) + 0.5;
    let uv = p / size;
    let edge = max(size.x, size.y);
    let horizon = 0.42 + 0.03 * sin(uv.x * 7.0);
    // Texture at several scales of the frame, and a little per-pixel noise.
    let detail = 0.5 * noise(p, edge / 9.0, 11u) + 0.3 * noise(p, edge / 60.0, 23u) + 0.2 * noise(p, edge / 400.0, 37u);
    let grain = hash(vec2u(pixel + vec2i(8192))) - 0.5;
    var c: vec3f;
    if (uv.y < horizon) {
        // Sky, paler towards the horizon, with clouds and a sun far above white.
        let t = uv.y / horizon;
        c = mix(vec3f(0.08, 0.13, 0.32), vec3f(0.36, 0.42, 0.52), t);
        let cloud = smoothstep(0.55, 0.8, noise(p, edge / 12.0, 5u) * 0.7 + noise(p, edge / 50.0, 7u) * 0.3);
        c = mix(c, vec3f(0.7, 0.7, 0.72), cloud * 0.8);
        let sun = length((uv - vec2f(0.72, 0.16)) * size / edge);
        c += vec3f(9.0, 7.5, 5.0) * (1.0 - smoothstep(0.018, 0.022, sun)) + vec3f(0.6, 0.45, 0.25) * exp(-sun * 18.0);
        // A skyline: blocks with hard edges against the sky.
        let column = floor(uv.x * 23.0);
        let roof = horizon - 0.04 - 0.12 * hash(vec2u(u32(column), 3u));
        if (uv.y > roof && hash(vec2u(u32(column), 9u)) > 0.35) {
            c = vec3f(0.05, 0.05, 0.06) + vec3f(0.04, 0.035, 0.03) * detail;
            let pane = fract(uv * vec2f(23.0 * 6.0, 160.0));
            if (pane.x > 0.35 && pane.x < 0.65 && pane.y > 0.3 && pane.y < 0.7 && hash(vec2u(p / 9.0)) > 0.6) {
                c = vec3f(1.4, 1.0, 0.45);
            }
        }
    } else {
        // Ground: grass and earth, textured at every scale, darker towards the bottom.
        let t = (uv.y - horizon) / (1.0 - horizon);
        c = mix(vec3f(0.09, 0.14, 0.04), vec3f(0.16, 0.10, 0.05), noise(p, edge / 20.0, 41u)) * (0.4 + 1.2 * detail) * (1.1 - 0.6 * t);
        // A face-like patch, and saturated things.
        let face = length((uv - vec2f(0.36, 0.66)) * vec2f(1.0, size.y / size.x) / vec2f(0.07, 0.1));
        c = mix(c, vec3f(0.42, 0.24, 0.16) * (0.85 + 0.3 * detail), 1.0 - smoothstep(0.9, 1.0, face));
        let cell = floor(uv * vec2f(12.0, 10.0));
        let which = hash(vec2u(cell) + vec2u(51u, 0u));
        if (uv.y > 0.8 && which > 0.7) {
            var colours = array<vec3f, 4>(vec3f(0.6, 0.03, 0.02), vec3f(0.65, 0.5, 0.02), vec3f(0.02, 0.35, 0.5), vec3f(0.3, 0.05, 0.45));
            c = colours[u32(which * 13.0) % 4u] * (0.8 + 0.4 * detail);
        }
    }
    return max(c * (1.0 + 0.04 * grain), vec3f(0.0));
}

@compute @workgroup_size(16, 16)
fn pattern(@builtin(global_invocation_id) id: vec3u) {
    if (!in_rect(id.xy, params.rect)) { return; }
    let texel = rect_pixel(id.xy, params.rect);
    let first = (params.origin + texel) * params.k;
    let last = min(first + vec2i(params.k), params.size);
    var sum = vec3f(0.0);
    for (var y = first.y; y < last.y; y++) {
        for (var x = first.x; x < last.x; x++) {
            sum += scene(vec2i(x, y));
        }
    }
    textureStore(output, texel, vec4f(sum / f32((last.x - first.x) * (last.y - first.y)), 1.0));
}
