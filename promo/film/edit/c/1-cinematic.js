// A cinematic grade: more contrast and deeper blacks, cool shadows against warm light, a glow
// around the lit rock, the corners held down.
const image = photo.current;
image.adjust({ contrast: 24, highlights: -47, shadows: 16, blacks: -30, whites: -8, vibrance: 11, clarity: 14, dehaze: 14, vignette: -40 });
image.curves.set("rgb", [[0, 0.02], [0.2, 0.119], [0.5, 0.5], [0.8, 0.881], [1, 0.96]]);
image.grading.set("shadows", { hue: 205, saturation: 0.338 });
image.grading.set("highlights", { hue: 32, saturation: 0.27 });
image.grading.configure({ blending: 0.55, balance: 0.15 });
image.hsl.adjust("orange", { saturation: 16, luminance: 5 });
image.halation.set({ amount: 24, radius: 30, threshold: 72 });
image.getState().global;
