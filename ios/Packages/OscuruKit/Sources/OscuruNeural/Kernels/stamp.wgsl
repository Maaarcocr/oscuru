// Writes `value` at `index`: run at the end of each submission of the image pass, so that reading
// the stamps back tells whether the device ran every submission (a Metal device that has dropped a
// command buffer goes on accepting work and running none of it, silently).
struct Params {
    index: u32,
    value: u32,
    pad0: u32,
    pad1: u32,
}

@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage, read_write> stamps: array<u32>;

@compute @workgroup_size(1)
fn main() {
    stamps[p.index] = p.value;
}
