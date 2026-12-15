// A kept development taken to another one by a 3 × 3 matrix (SceneSource.recolouring): each
// pixel's colour multiplied by the matrix.

struct Params {
    size: vec2i,
    // The matrix's rows.
    r0: vec4f,
    r1: vec4f,
    r2: vec4f,
}

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (any(p >= params.size)) { return; }
    let c = textureLoad(source, p, 0).rgb;
    textureStore(output, p, vec4f(dot(params.r0.xyz, c), dot(params.r1.xyz, c), dot(params.r2.xyz, c), 1.0));
}
