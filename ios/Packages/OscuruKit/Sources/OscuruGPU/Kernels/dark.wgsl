// Square minima of the least primary at two scales. The inner square
// estimates the local veil. The wider one rejects small lights when
// estimating the colour of the air for the whole frame.
struct Params {
    radius: i32,
    air: i32,
    vertical: u32,
}
@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rg32float, write>;

@compute @workgroup_size(16, 16)
fn minimum(@builtin(global_invocation_id) id: vec3u) {
    let size = vec2i(textureDimensions(source));
    let p = vec2i(id.xy);
    if (any(p >= size)) { return; }
    var value = vec2f(3.402823e38);
    let r = params.radius;
    let rr = params.air;
    if (params.vertical == 0u) {
        for (var x = max(p.x - rr, 0); x <= min(p.x + rr, size.x - 1); x++) {
            let c = textureLoad(source, vec2i(x, p.y), 0).rgb;
            let v = min(c.r, min(c.g, c.b));
            value.y = min(value.y, v);
            if (abs(x - p.x) <= r) { value.x = min(value.x, v); }
        }
    } else {
        for (var y = max(p.y - rr, 0); y <= min(p.y + rr, size.y - 1); y++) {
            let v = textureLoad(source, vec2i(p.x, y), 0).rg;
            value.y = min(value.y, v.y);
            if (abs(y - p.y) <= r) { value.x = min(value.x, v.x); }
        }
    }
    textureStore(output, p, vec4f(max(value, vec2f(0.0)), 0.0, 0.0));
}
