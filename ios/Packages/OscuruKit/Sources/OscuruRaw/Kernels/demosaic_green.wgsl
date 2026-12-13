// Demosaic, step 3: green at the red and blue photosites, the differences along each of the four
// directions weighted by how little they change on that side (the gradient-based threshold-free
// way); green photosites keep their own.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var differences: texture_2d<f32>;
@group(0) @binding(3) var sums: texture_2d<f32>;
@group(0) @binding(4) var output: texture_storage_2d<r32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let p = vec2i(id.xy);
    if (p.x >= params.size.x || p.y >= params.size.y) { return; }
    var g = forward(textureLoad(mosaic, p, 0).r, params.curve);
    let channel = colour(p);
    if (channel != 1) {
        let epsilon = 1e-10;
        let a = textureLoad(sums, vec2i(p.x, my(p.y - 2)), 0).y + epsilon;
        let b = textureLoad(sums, vec2i(p.x, my(p.y + 2)), 0).y + epsilon;
        let c = textureLoad(sums, vec2i(mx(p.x - 2), p.y), 0).x + epsilon;
        let d = textureLoad(sums, vec2i(mx(p.x + 2), p.y), 0).x + epsilon;
        let wn = 1.0 / (a * a);
        let ws = 1.0 / (b * b);
        let ww = 1.0 / (c * c);
        let we = 1.0 / (d * d);
        let here = textureLoad(differences, p, 0).xy;
        let north = (textureLoad(differences, vec2i(p.x, my(p.y - 2)), 0).y + textureLoad(differences, vec2i(p.x, my(p.y - 1)), 0).y + here.y) / 3.0;
        let south = (here.y + textureLoad(differences, vec2i(p.x, my(p.y + 1)), 0).y + textureLoad(differences, vec2i(p.x, my(p.y + 2)), 0).y) / 3.0;
        let west = (textureLoad(differences, vec2i(mx(p.x - 2), p.y), 0).x + textureLoad(differences, vec2i(mx(p.x - 1), p.y), 0).x + here.x) / 3.0;
        let east = (here.x + textureLoad(differences, vec2i(mx(p.x + 1), p.y), 0).x + textureLoad(differences, vec2i(mx(p.x + 2), p.y), 0).x) / 3.0;
        let mass = wn + ws + ww + we;
        g += (wn * north + ws * south + ww * west + we * east) / mass;
        let blend = select(params.green_blend.x, params.green_blend.y, channel == 2);
        if (blend > 0.0) {
            // Demosaic.bayer: favour measured green unless the discrepancy
            // exceeds four sensor deviations on the interpolation curve.
            let gn = forward(textureLoad(mosaic, vec2i(p.x, my(p.y - 1)), 0).r, params.curve);
            let gs = forward(textureLoad(mosaic, vec2i(p.x, my(p.y + 1)), 0).r, params.curve);
            let gw = forward(textureLoad(mosaic, vec2i(mx(p.x - 1), p.y), 0).r, params.curve);
            let ge = forward(textureLoad(mosaic, vec2i(mx(p.x + 1), p.y), 0).r, params.curve);
            let base = (wn * gn + ws * gs + ww * gw + we * ge) / mass;
            let m = max(base, 0.0);
            let level = m * (m + 2.0 * params.curve.y);
            let model = select(params.model.xy, params.model.zw, channel == 2);
            let v = max(4.0 * (model.x * level + model.y), 1e-14);
            let w = v / (v + (g - base) * (g - base) * (params.curve.x + level));
            g = mix(g, base, blend * w);
        }
    }
    textureStore(output, p, vec4f(g, 0.0, 0.0, 0.0));
}
