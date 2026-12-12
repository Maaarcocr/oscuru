// Demosaic, step 4: green minus red and green minus blue at the red and blue photosites: known at
// a colour's own photosites, and at the other colour's from its four diagonal neighbours.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var green: texture_2d<f32>;
@group(0) @binding(3) var output: texture_storage_2d<rg32float, write>;

fn known(x: i32, y: i32) -> f32 {
    let p = vec2i(x, y);
    return textureLoad(green, p, 0).r - forward(textureLoad(mosaic, p, 0).r, params.curve);
}

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    let c = colour(p);
    if (c == 1) {
        textureStore(output, p, vec4f(0.0));
        return;
    }
    let ym = my(p.y - 1);
    let yp = my(p.y + 1);
    let xm = mx(p.x - 1);
    let xp = mx(p.x + 1);
    let own = known(p.x, p.y);
    let other = 0.25 * (known(xm, ym) + known(xp, ym) + known(xm, yp) + known(xp, yp));
    textureStore(output, p, vec4f(select(other, own, c == 0), select(other, own, c == 2), 0.0, 0.0));
}
