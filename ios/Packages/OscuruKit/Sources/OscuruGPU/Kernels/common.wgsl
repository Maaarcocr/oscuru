// Helpers every kernel may include (`//! include "common"`).

// A kernel's rectangle: vec4i(x, y, width, height), in pixels from the top-left corner.
// Whether invocation `id` falls inside it (dispatches are rounded up to whole workgroups).
fn in_rect(id: vec2u, rect: vec4i) -> bool {
    return i32(id.x) < rect.z && i32(id.y) < rect.w;
}

// The pixel invocation `id` works on, in the texture's own coordinates.
fn rect_pixel(id: vec2u, rect: vec4i) -> vec2i {
    return rect.xy + vec2i(id.xy);
}

// A pixel of a texture, with coordinates clamped to its edges (edge pixels repeat outward).
fn load_clamped(t: texture_2d<f32>, p: vec2i) -> vec4f {
    let size = vec2i(textureDimensions(t));
    return textureLoad(t, clamp(p, vec2i(0), size - vec2i(1)), 0);
}
