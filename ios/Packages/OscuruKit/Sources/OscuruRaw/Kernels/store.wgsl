// Writes a picture developed on the processor into the target texture at an origin.

struct Params {
    size: vec2i,
    destination: vec2i,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rgba16float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    textureStore(output, params.destination + p, vec4f(textureLoad(source, p, 0).rgb, 1.0));
}
