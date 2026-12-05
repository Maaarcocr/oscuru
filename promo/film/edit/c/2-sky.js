// The sky back: deeper and bluer above the peaks; the rock and the snow are left as they are.
const image = photo.current;
image.local.set("sky", {
  mask: { area: { type: "linear", from: [0.5, 0], to: [0.5, 0.55] }, color: { hue: 190, range: 70 } },
  adjust: { exposureEV: -0.94, highlights: -54, saturation: 40, dehaze: 27 },
});
image.hsl.adjust("aqua", { hue: 16, saturation: 14, luminance: -16 });
image.hsl.adjust("blue", { saturation: 16, luminance: -24 });
photo.show("mask", { mask: "sky" });
image.local.list().map((l) => l.name);
