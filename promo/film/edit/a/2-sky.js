// The sky back: deeper and bluer above the peaks; the rock and the snow are left as they are.
const image = photo.current;
image.local.set("sky", {
  mask: { area: { type: "linear", from: [0.5, 0], to: [0.5, 0.55] }, color: { hue: 190, range: 70 } },
  adjust: { exposureEV: -0.45, highlights: -26, saturation: 20, dehaze: 13 },
});
image.hsl.adjust("aqua", { hue: 8, saturation: 6, luminance: -8 });
image.hsl.adjust("blue", { saturation: 8, luminance: -12 });
photo.show("mask", { mask: "sky" });
image.local.list().map((l) => l.name);
