// A cinematic grade: more contrast and deeper blacks, cool shadows against warm light, a glow
// around the lit rock, the corners held down.
const image = photo.current;
image.adjust({ contrast: 18, highlights: -35, shadows: 12, blacks: -22, whites: -6, vibrance: 8, clarity: 10, dehaze: 10, vignette: -30 });
image.curves.set("rgb", [[0, 0.015], [0.2, 0.14], [0.5, 0.5], [0.8, 0.86], [1, 0.97]]);
image.grading.set("shadows", { hue: 205, saturation: 0.25 });
image.grading.set("highlights", { hue: 32, saturation: 0.2 });
image.grading.configure({ blending: 0.55, balance: 0.15 });
image.hsl.adjust("orange", { saturation: 12, luminance: 4 });
image.halation.set({ amount: 18, radius: 30, threshold: 72 });
image.getState().global;
