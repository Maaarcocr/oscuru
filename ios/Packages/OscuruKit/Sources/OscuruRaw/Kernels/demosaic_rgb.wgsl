// Demosaic, step 5: red and blue everywhere (at green photosites from the four neighbours, weighted
// as green was), off the demosaic's curve back to linear light.

//! raw "raw"
//! raw "demosaic_params"

@group(0) @binding(1) var mosaic: texture_2d<f32>;
@group(0) @binding(2) var green: texture_2d<f32>;
@group(0) @binding(3) var colours: texture_2d<f32>;
@group(0) @binding(4) var sums: texture_2d<f32>;
@group(0) @binding(5) var output: texture_storage_2d<rgba32float, write>;

@compute @workgroup_size(16, 16)
fn main(@builtin(global_invocation_id) id: vec3u) {
    let local = vec2i(id.xy);
    if (any(local >= params.crop.zw)) { return; }
    let p = params.crop.xy + local;
    let g = textureLoad(green, p, 0).r;
    var r: f32;
    var b: f32;
    switch colour(p) {
        case 0: {
            r = forward(textureLoad(mosaic, p, 0).r, params.curve);
            b = g - textureLoad(colours, p, 0).y;
        }
        case 2: {
            r = g - textureLoad(colours, p, 0).x;
            b = forward(textureLoad(mosaic, p, 0).r, params.curve);
        }
        default: {
            let epsilon = 1e-10;
            let n = textureLoad(sums, vec2i(p.x, my(p.y - 2)), 0).y + epsilon;
            let s = textureLoad(sums, vec2i(p.x, my(p.y + 2)), 0).y + epsilon;
            let w = textureLoad(sums, vec2i(mx(p.x - 2), p.y), 0).x + epsilon;
            let e = textureLoad(sums, vec2i(mx(p.x + 2), p.y), 0).x + epsilon;
            let wn = 1.0 / (n * n);
            let ws = 1.0 / (s * s);
            let ww = 1.0 / (w * w);
            let we = 1.0 / (e * e);
            let total = wn + ws + ww + we;
            let north = textureLoad(colours, vec2i(p.x, my(p.y - 1)), 0).xy;
            let south = textureLoad(colours, vec2i(p.x, my(p.y + 1)), 0).xy;
            let west = textureLoad(colours, vec2i(mx(p.x - 1), p.y), 0).xy;
            let east = textureLoad(colours, vec2i(mx(p.x + 1), p.y), 0).xy;
            let d = (wn * north + ws * south + ww * west + we * east) / total;
            r = g - d.x;
            b = g - d.y;
        }
    }
    textureStore(output, local, vec4f(inverse(r, params.curve), inverse(g, params.curve), inverse(b, params.curve), 0.0));
}
