// Layer normalisation of each row of `x` (C values, C a multiple of 4 up to 4096), into `out`
// (which may be `x` itself: each row is read whole before it is written).
struct Params {
    rows: u32,
    channels: u32,
    epsilon: f32,
    offset: u32, // the weights in `weights`: C scales, then C offsets
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read_write> x: array<f32>;
@group(0) @binding(2) var<storage, read> weights: array<f32>;
@group(0) @binding(3) var<storage, read_write> out: array<f32>;

var<workgroup> partial: array<f32, 256>;

fn total(value: f32, local: u32) -> f32 {
    partial[local] = value;
    workgroupBarrier();
    for (var stride = 128u; stride > 0u; stride /= 2u) {
        if (local < stride) { partial[local] += partial[local + stride]; }
        workgroupBarrier();
    }
    let sum = partial[0];
    workgroupBarrier();
    return sum;
}

@compute @workgroup_size(256)
fn main(@builtin(workgroup_id) group: vec3<u32>, @builtin(local_invocation_index) local: u32) {
    let row = group.x + group.y * 65535u;
    if (row >= p.rows) { return; }
    let base = row * p.channels;
    let per = p.channels / 256u; // values an invocation holds, at most 16
    var values: array<f32, 16>;
    var sum = 0.0;
    for (var i = 0u; i < per; i++) {
        values[i] = x[base + local + 256u * i];
        sum += values[i];
    }
    let mean = total(sum, local) / f32(p.channels);
    var squares = 0.0;
    for (var i = 0u; i < per; i++) {
        let d = values[i] - mean;
        squares += d * d;
    }
    let spread = inverseSqrt(total(squares, local) / f32(p.channels) + p.epsilon);
    for (var i = 0u; i < per; i++) {
        let c = local + 256u * i;
        out[base + c] = (values[i] - mean) * spread * weights[p.offset + c] + weights[p.offset + p.channels + c];
    }
}
