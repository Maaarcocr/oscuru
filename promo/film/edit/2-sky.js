// The sky back: deeper and bluer above the peaks; the rock and the snow are left as they are.
const image = photo.current;
image.local.set("sky", {
  mask: { area: { type: "linear", from: [0.5, 0], to: [0.5, 0.55] }, color: { hue: 190, range: 70 } },
  adjust: { exposureEV: -0.7, highlights: -40, saturation: 30, dehaze: 20 },
});
image.hsl.adjust("aqua", { hue: 12, saturation: 10, luminance: -12 });
image.hsl.adjust("blue", { saturation: 12, luminance: -18 });
photo.show("mask", { mask: "sky" });
image.local.list().map((l) => l.name);
