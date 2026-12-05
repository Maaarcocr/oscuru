// A cinematic grade: more contrast and deeper blacks, cool shadows against warm light, a glow
// around the lit rock, the corners held down.
const image = photo.current;
image.adjust({ contrast: 12, highlights: -23, shadows: 8, blacks: -14, whites: -4, vibrance: 5, clarity: 6, dehaze: 6, vignette: -20 });
image.curves.set("rgb", [[0, 0.01], [0.2, 0.161], [0.5, 0.5], [0.8, 0.839], [1, 0.981]]);
image.grading.set("shadows", { hue: 205, saturation: 0.163 });
image.grading.set("highlights", { hue: 32, saturation: 0.13 });
image.grading.configure({ blending: 0.55, balance: 0.15 });
image.hsl.adjust("orange", { saturation: 8, luminance: 3 });
image.halation.set({ amount: 12, radius: 30, threshold: 72 });
image.getState().global;
