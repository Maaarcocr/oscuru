// Demosaic, step 2: how much each difference changes across a pixel (|dh(x − 1) − dh(x + 1)|, and
// the same for dv down the column), summed over the 5 × 5 pixels around each pixel. A workgroup
// works the changes out once for its tile and the two pixels around it, in workgroup memory.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var differences: texture_2d<f32>;
@group(0) @binding(2) var output: texture_storage_2d<rg32float, write>;

const side = 16;
const span = 20;
var<workgroup> changes: array<vec2f, 400>;

@compute @workgroup_size(16, 16)
fn main(@builtin(workgroup_id) group: vec3u, @builtin(local_invocation_id) lid: vec3u, @builtin(local_invocation_index) index: u32) {
    let first = vec2i(group.xy) * side - vec2i(2);
    for (var i = i32(index); i < span * span; i += side * side) {
        // Each place holds the change at its mirrored pixel, as the reference sums them.
        let q = vec2i(mx(first.x + i % span), my(first.y + i / span));
        let h = textureLoad(differences, vec2i(mx(q.x - 1), q.y), 0).x - textureLoad(differences, vec2i(mx(q.x + 1), q.y), 0).x;
        let v = textureLoad(differences, vec2i(q.x, my(q.y - 1)), 0).y - textureLoad(differences, vec2i(q.x, my(q.y + 1)), 0).y;
        changes[i] = vec2f(abs(h), abs(v));
    }
    workgroupBarrier();
    let local = vec2i(lid.xy);
    let p = vec2i(group.xy) * side + local;
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var sum = vec2f(0.0);
    for (var dy = 0; dy < 5; dy++) {
        for (var dx = 0; dx < 5; dx++) {
            sum += changes[(local.y + dy) * span + local.x + dx];
        }
    }
    textureStore(output, p, vec4f(sum, 0.0, 0.0));
}
