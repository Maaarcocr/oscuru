// Lays a picture developed at another size than the photo's into the output texture: each output
// pixel samples the picture where the photo pixel's centre falls (Catmull-Rom, the picture's edges
// extended).

struct Params {
    // The output region's size, and where it goes in the output texture.
    size: vec2i,
    destination: vec2i,
    // The region's origin, in the photo's pixels at 1 / k.
    region: vec2i,
    // Where the picture texture starts, in the picture's pixels at 1 / m, and its size.
    origin: vec2i,
    extent: vec2i,
    // The picture's pixels (at 1 / m) per photo pixel (at 1 / k), along x and y.
    step: vec2f,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var picture: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba16float, write>;

// Catmull-Rom's weights for the taps at -1, 0, 1 and 2 around a place t (0…1) past tap 0.
fn weights(t: f32) -> vec4f {
    let t2 = t * t;
    let t3 = t2 * t;
    return vec4f(
        0.5 * (-t3 + 2.0 * t2 - t),
        0.5 * (3.0 * t3 - 5.0 * t2 + 2.0),
        0.5 * (-3.0 * t3 + 4.0 * t2 + t),
        0.5 * (t3 - t2));
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let at = (vec2f(params.region + p) + 0.5) * params.step - 0.5 - vec2f(params.origin);
    let first = vec2i(floor(at));
    let wx = weights(at.x - floor(at.x));
    let wy = weights(at.y - floor(at.y));
    var sum = vec3f(0.0);
    for (var j = 0; j < 4; j++) {
        let y = clamp(first.y - 1 + j, 0, params.extent.y - 1);
        var row = vec3f(0.0);
        for (var i = 0; i < 4; i++) {
            let x = clamp(first.x - 1 + i, 0, params.extent.x - 1);
            row += wx[i] * textureLoad(picture, vec2i(x, y), 0).rgb;
        }
        sum += wy[j] * row;
    }
    textureStore(output, params.destination + p, vec4f(sum, 1.0));
}
