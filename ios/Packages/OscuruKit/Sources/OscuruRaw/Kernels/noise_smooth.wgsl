// Noise reduction: the plain à trous smoothing of all four channels at a spacing (the local levels
// the noise is read from, and the colour levels' guide).

//! raw "raw"
//! raw "noise_params"

@group(0) @binding(1) var source: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<{{FORMAT}}, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var sum = vec4f(0.0);
    for (var ky = 0; ky < 5; ky++) {
        let y = tap(p.y, ky, params.size.y);
        var row = vec4f(0.0);
        for (var kx = 0; kx < 5; kx++) {
            row += b3(kx) * textureLoad(source, vec2i(tap(p.x, kx, params.size.x), y), 0);
        }
        sum += b3(ky) * row;
    }
    textureStore(output, p, sum);
}
