// Generated from ios/Packages/OscuruKit/Sources/OscuruCore/PhotoAPI.swift by `UPDATE_API_DOCS=1 swift test`. Do not edit by hand.

/**
 * Oscuru edit-script API.
 *
 * A script is ordinary JavaScript that runs on the phone, in a JavaScript context kept for as
 * long as this photo is open: a REPL. Declarations made with `var`, function declarations and
 * anything you put on `globalThis` are still there in your next call; `let` and `const` last
 * for one call. The value of the script's last expression comes back to you.
 *
 * The only things a script can reach are the global `photo`, `console`, and standard
 * JavaScript (Math, JSON, arrays, objects, Map, Set, …). There is no network, file system,
 * timers or modules.
 *
 * Each call is a transaction on the photo's settings. Changes you make are in effect at once
 * inside the script (statistics and `photo.show` see them) and become the photo's settings, as
 * one undo step, when the script ends. If it throws, every change it made is discarded.
 *
 * Scripts never touch pixels. They set development parameters; the phone's RAW engine renders them.
 */
declare const photo: PhotoEditor;

interface PhotoEditor {
  /** The photo open in the editor. */
  readonly current: PhotoDocument;

  /**
   * Adds a picture to what you get back from this call, so you can look at it.
   *   "current"  the photo with the settings as they are at this point in the script (default)
   *   "before"   the photo as it was when the person gave this instruction
   *   "original" the photo as opened, with no edits (same crop)
   *   "mask"     the photo as it is now with the area of the local adjustment named in
   *              `options.mask` painted red, and how much of the frame it covers
   *   "depth"    how far each part of the frame is, as greys from black (nearest) to white
   *              (farthest): the scale of a mask's `depth` range, to choose its from and to
   *   "frame"    one frame of the shot alone, as it was taken (`options.frame`, counted from 1),
   *              with the settings as they are: only for a photo whose frames were kept
   *              (see `photo.current.frames`)
   * `region` zooms in on part of the frame, given as fractions from its top-left corner, to
   * judge detail, noise, skin or edges. `maxEdge` is the long edge in pixels (default 1024,
   * up to 2000).
   *
   * You do not need this for the usual case: whenever a script changes the photo, the reply
   * already includes it before your edits and as it is now.
   */
  show(which?: "current" | "before" | "original" | "mask" | "depth" | "frame", options?: { region?: Region; maxEdge?: number; mask?: string; frame?: number }): void;

  /**
   * Notes on how experienced photographers, retouchers and colourists develop a kind of
   * picture, and worked examples. Read the one that fits the photo or the request before you
   * start; without a topic, the list. Topics: "skin", "portrait", "landscape", "backlight", "mixed-light", "night", "noise", "black-and-white", "film", "cinematic", "examples".
   */
  guide(topic?: string): string;

  /**
   * The person's saved styles: looks they can put on any photo, as Camera Raw settings. A
   * style made here carries every setting but the photo's own (exposure, sharpening, noise
   * reduction), with white balance as a shift from as shot; crop and local adjustments stay
   * with each photo.
   */
  readonly styles: {
    /** Names of the saved styles. */
    list(): string[];
    /**
     * What a saved style is made of, without putting it on the photo: to tell the person what it
     * does, to judge whether it suits this photo, or to make a variation (change the settings
     * on the photo, then `save` under a new name).
     */
    get(name: string): SavedStyle;
    /** Applies a saved style to this photo: the settings it has replace the photo's. Exposure, sharpening, noise reduction and the crop stay; its local adjustments are added, replacing any of the same name. */
    apply(name: string): void;
    /** Saves the photo's current look (every setting but its exposure, sharpening and noise reduction, and the local adjustments whose masks fit any photo: subject, people, radial, linear, frame; not the crop, or masks of objects, outlines or brush strokes) as a style. Saving under an existing name replaces it. */
    save(name: string): void;
    delete(name: string): void;
  };
}

interface PhotoDocument {
  /** A copy of the settings as they are now, including changes made earlier in this script. */
  getState(): EditingState;
  /** Facts about the file and how it was shot. */
  getMetadata(): ImageMetadata;
  /** Histogram of the photo rendered with the settings as they are now. */
  getHistogram(): Histogram;
  /** Statistics of the photo rendered with the settings as they are now. */
  getStatistics(): ImageStatistics;

  /**
   * Sets develop settings to absolute values. They are Camera Raw's own settings, with the
   * names, ranges and units of Lightroom Classic and of an XMP preset (`DevelopSettings`),
   * so whatever you know about Lightroom applies here. Settings left out keep their current
   * value, so to nudge one read it first:
   * `set({ Exposure2012: getState().develop.Exposure2012 + 0.3 })`. Tone curves are point lists
   * from 0 to 255; ConvertToGrayscale turns the photo black and white, with the GrayMixer
   * settings deciding how bright each colour range becomes.
   *
   * In the RAW engine they apply in Lightroom's order: white balance and exposure on linear
   * light, calibration, the basic tone controls (Highlights, Shadows and the presence
   * controls Texture, Clarity and Dehaze are local, adaptive to the photo), the parametric
   * curve, the point curves, then HSL, black and white, vibrance, saturation and colour
   * grading, then vignette, halation and grain on the finished frame.
   */
  set(settings: Partial<DevelopSettings>): void;

  /**
   * Local adjustments: changes to part of the photo.          /**
   * Local adjustments: changes to part of the photo. Each has a name you choose, a mask that says
   * where it applies, and what it changes there, relative to the rest of the photo. They apply in
   * order, after the global tone and colour, to the frame as cropped. Check a mask with
   * `photo.show("mask", { mask: name })` before relying on it.
   *
   * Its settings are Camera Raw's local ones (LocalExposure2012, LocalTemperature…), and inside its
   * mask it has the photo's colour tools too: tone curves, HSL per colour range and colour
   * grading, with the same names as the photo's, working as they do but only there. With a
   * mask's `color` range, LocalHue, LocalSaturation, LocalExposure2012 and LocalUniformity change
   * one colour in one place (a jacket, a sky, skin). Inside the mask, in this order: white
   * balance, tone (exposure, dehaze, contrast, highlights, shadows), curves, hue and uniformity,
   * HSL, grading, saturation, clarity.
   */
  readonly local: {
    /**
     * Creates the local adjustment `name`, or changes it if it exists. A new one needs a mask.
     * A mask given replaces the old one; settings left out keep their value (no change, for a
     * new one), as in `set`.
     */
    set(name: string, settings: LocalChanges): void;
    get(name: string): LocalAdjustment;
    list(): LocalAdjustment[];
    remove(name: string): void;
    /** Removes them all. */
    reset(): void;
  };

  /** Crops, straightens, turns or flips. Values left out keep their current value. */
  crop(settings: Partial<CropSettings>): void;

  /**
   * The frames of the shot. With Frames on, Oscuru's camera takes several RAW frames of one
   * scene, one after another, and keeps each beside the photo. How they become the picture is
   * a setting like any other, and yours to decide: which frame it is built on, which frames
   * go into it, and what becomes of whatever moved between them. Nothing is invented: every
   * photosite of the picture comes from the frames. A photo without kept frames has none of
   * this (`list()` is empty, `merge` throws).
   *
   * The frames are merged as RAW, before any development, so every other setting applies to
   * the merged picture as to any RAW. Merging takes a few seconds; a merge already made is kept.
   */
  readonly frames: {
    /** Each frame, in the order taken. Empty when the photo has no kept frames. */
    list(): FrameInfo[];
    /** How the frames are merged now. */
    get(): FrameMerge;
    /**
     * Merges the frames another way, and says what lining them up found. Settings left out
     * keep their value; `areas`, when given, replaces all the areas. Look at the result (the
     * reply's pictures, or `photo.show` with a region) before telling the person it worked.
     */
    merge(settings: Partial<FrameMerge>): FrameMergeReport;
    /** Back to the way the camera merged them. */
    reset(): void;
  };

  /**
   * Puts settings back to how the photo was opened: a panel of them (default "all"), or the
   * settings named in a list, such as `["Clarity2012", "Dehaze"]`.
   */
  reset(what?: ResetSection | string[]): void;

  /** Discards the changes this script has made so far. */
  revert(): void;
}

type ResetSection = "all" | "light" | "whiteBalance" | "presence" | "curves" | "hsl" | "grayscale" | "grading" | "calibration" | "detail" | "lens" | "effects" | "local" | "crop" | "frames" | "profile";
/** [input, output], both 0 to 255, as in Camera Raw. */
type CurvePoint = [number, number];
/** Part of the frame, as fractions from its top-left corner. */
interface Region { x: number; y: number; width: number; height: number; }

/**
 * Camera Raw's develop settings, by their XMP (crs:) names. Every one is a number but the
 * tone curves (point lists, 0 to 255) and ConvertToGrayscale. The Halation settings are
 * Oscuru's own.
 */
interface DevelopSettings {
  /** Exposure in photographic stops, on linear scene light (in the RAW decoder for RAW files). Range -5 to 5 stops. Default 0. */
  Exposure2012: number;
  /** Contrast around mid-grey. Positive is an S-curve, negative flattens. Range -100 to 100. Default 0. */
  Contrast2012: number;
  /** Negative recovers bright areas (local, keeps their contrast); positive brightens them. Range -100 to 100. Default 0. */
  Highlights2012: number;
  /** Positive opens dark areas (local, keeps their contrast); negative deepens them. Range -100 to 100. Default 0. */
  Shadows2012: number;
  /** The white point: positive brightens the top of the range and can clip, negative pulls it down. Range -100 to 100. Default 0. */
  Whites2012: number;
  /** The black point: negative deepens and can clip, positive lifts (a matte look). Range -100 to 100. Default 0. */
  Blacks2012: number;
  /** White balance in Kelvin: a higher value makes the photo warmer. Range 2000 to 50000 K. Starts at the as-shot value (getMetadata().asShot). */
  Temperature: number;
  /** White balance tint: negative is greener, positive is more magenta. Range -150 to 150. Starts at the as-shot value (getMetadata().asShot). */
  Tint: number;
  /** Fine local contrast (small details). Negative smooths. Range -100 to 100. Default 0. */
  Texture: number;
  /** Mid-size local contrast. Negative gives a soft glow. Range -100 to 100. Default 0. */
  Clarity2012: number;
  /** Positive removes a veil (deeper blacks, more colour), negative adds one. Range -100 to 100. Default 0. */
  Dehaze: number;
  /** Saturation that favours muted colours and protects skin tones. Range -100 to 100. Default 0. */
  Vibrance: number;
  /** Uniform saturation. -100 is black and white. Range -100 to 100. Default 0. */
  Saturation: number;
  /** Master point curve, applied after the parametric curve. Default [[0, 0], [255, 255]]. */
  ToneCurvePV2012: CurvePoint[];
  /** Red channel point curve, after the master. */
  ToneCurvePV2012Red: CurvePoint[];
  /** Green channel point curve, after the master. */
  ToneCurvePV2012Green: CurvePoint[];
  /** Blue channel point curve, after the master. */
  ToneCurvePV2012Blue: CurvePoint[];
  /** Parametric curve: the brightest region. Range -100 to 100. Default 0. */
  ParametricHighlights: number;
  /** Parametric curve: the light midtones. Range -100 to 100. Default 0. */
  ParametricLights: number;
  /** Parametric curve: the dark midtones. Range -100 to 100. Default 0. */
  ParametricDarks: number;
  /** Parametric curve: the darkest region. Range -100 to 100. Default 0. */
  ParametricShadows: number;
  /** Parametric curve: where shadows end and darks begin, 0 black to 100 white. Range 10 to 70. Default 25. */
  ParametricShadowSplit: number;
  /** Parametric curve: where darks end and lights begin. Range 20 to 80. Default 50. */
  ParametricMidtoneSplit: number;
  /** Parametric curve: where lights end and highlights begin. Range 30 to 90. Default 75. */
  ParametricHighlightSplit: number;
  /** Shifts the hue of the red range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentRed: number;
  /** Saturation of the red range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentRed: number;
  /** Brightness of the red range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentRed: number;
  /** Shifts the hue of the orange range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentOrange: number;
  /** Saturation of the orange range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentOrange: number;
  /** Brightness of the orange range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentOrange: number;
  /** Shifts the hue of the yellow range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentYellow: number;
  /** Saturation of the yellow range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentYellow: number;
  /** Brightness of the yellow range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentYellow: number;
  /** Shifts the hue of the green range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentGreen: number;
  /** Saturation of the green range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentGreen: number;
  /** Brightness of the green range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentGreen: number;
  /** Shifts the hue of the aqua range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentAqua: number;
  /** Saturation of the aqua range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentAqua: number;
  /** Brightness of the aqua range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentAqua: number;
  /** Shifts the hue of the blue range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentBlue: number;
  /** Saturation of the blue range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentBlue: number;
  /** Brightness of the blue range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentBlue: number;
  /** Shifts the hue of the purple range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentPurple: number;
  /** Saturation of the purple range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentPurple: number;
  /** Brightness of the purple range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentPurple: number;
  /** Shifts the hue of the magenta range; ±100 is about ±30° around the colour wheel. Range -100 to 100. Default 0. */
  HueAdjustmentMagenta: number;
  /** Saturation of the magenta range. -100 removes its colour. Range -100 to 100. Default 0. */
  SaturationAdjustmentMagenta: number;
  /** Brightness of the magenta range. Range -100 to 100. Default 0. */
  LuminanceAdjustmentMagenta: number;
  /** Black and white: the photo turned to grey, after HSL, with the GrayMixer settings. Default false. */
  ConvertToGrayscale: boolean;
  /** Black and white mix: how bright the red range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerRed: number;
  /** Black and white mix: how bright the orange range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerOrange: number;
  /** Black and white mix: how bright the yellow range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerYellow: number;
  /** Black and white mix: how bright the green range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerGreen: number;
  /** Black and white mix: how bright the aqua range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerAqua: number;
  /** Black and white mix: how bright the blue range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerBlue: number;
  /** Black and white mix: how bright the purple range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerPurple: number;
  /** Black and white mix: how bright the magenta range turns in black and white. Range -100 to 100. Default 0. */
  GrayMixerMagenta: number;
  /** Colour grading, shadows: hue of the tint (0 red, 60 yellow, 120 green, 180 cyan, 240 blue, 300 magenta). Range 0 to 360 °. Default 0. */
  SplitToningShadowHue: number;
  /** Colour grading, shadows: strength of the tint. 5 to 20 is a typical grade. Range 0 to 100. Default 0. */
  SplitToningShadowSaturation: number;
  /** Colour grading, shadows: darkens or brightens them. Range -100 to 100. Default 0. */
  ColorGradeShadowLum: number;
  /** Colour grading, midtones: hue of the tint. Range 0 to 360 °. Default 0. */
  ColorGradeMidtoneHue: number;
  /** Colour grading, midtones: strength of the tint. Range 0 to 100. Default 0. */
  ColorGradeMidtoneSat: number;
  /** Colour grading, midtones: darkens or brightens them. Range -100 to 100. Default 0. */
  ColorGradeMidtoneLum: number;
  /** Colour grading, highlights: hue of the tint. Range 0 to 360 °. Default 0. */
  SplitToningHighlightHue: number;
  /** Colour grading, highlights: strength of the tint. Range 0 to 100. Default 0. */
  SplitToningHighlightSaturation: number;
  /** Colour grading, highlights: darkens or brightens them. Range -100 to 100. Default 0. */
  ColorGradeHighlightLum: number;
  /** Colour grading, global: hue of a tint over every tone. Range 0 to 360 °. Default 0. */
  ColorGradeGlobalHue: number;
  /** Colour grading, global: strength of that tint. Range 0 to 100. Default 0. */
  ColorGradeGlobalSat: number;
  /** Colour grading, global: darkens or brightens everything. Range -100 to 100. Default 0. */
  ColorGradeGlobalLum: number;
  /** Colour grading: how much the three tonal ranges overlap. 0 is separated, 100 is broad. Range 0 to 100. Default 50. */
  ColorGradeBlending: number;
  /** Colour grading: shifts the split between ranges. Positive gives highlights more of the image, negative shadows. Range -100 to 100. Default 0. */
  SplitToningBalance: number;
  /** Calibration: turns the red primary. Positive toward orange and yellow, negative toward magenta. Every colour with red in it moves with it: skin, warm light. Range -100 to 100. Default 0. */
  RedHue: number;
  /** Calibration: colourfulness of the red primary, skin above all. Range -100 to 100. Default 0. */
  RedSaturation: number;
  /** Calibration: turns the green primary. Positive toward cyan, negative toward yellow. Moves foliage, and skin a little. Range -100 to 100. Default 0. */
  GreenHue: number;
  /** Calibration: colourfulness of the green primary, foliage above all. Range -100 to 100. Default 0. */
  GreenSaturation: number;
  /** Calibration: turns the blue primary. Positive toward purple, negative toward cyan. Moves skies and water, and the shadows of warm colours. Range -100 to 100. Default 0. */
  BlueHue: number;
  /** Calibration: colourfulness of the blue primary. Positive gives the rich, clean colour of many film looks. Range -100 to 100. Default 0. */
  BlueSaturation: number;
  /** Calibration: tint of the shadows only. Negative greener, positive more magenta. Range -100 to 100. Default 0. */
  ShadowTint: number;
  /** Sharpening amount. Range 0 to 150. Starts at the RAW decoder's own value. */
  Sharpness: number;
  /** Luminance noise reduction. Range 0 to 100. Starts at the RAW decoder's own value. */
  LuminanceSmoothing: number;
  /** Colour noise reduction (RAW files only). Range 0 to 100. Starts at the RAW decoder's own value. */
  ColorNoiseReduction: number;
  /** How much fine detail luminance noise reduction keeps. Higher keeps more, and more noise. Range 0 to 100. Starts at the RAW decoder's own value. */
  LuminanceNoiseReductionDetail: number;
  /** How much local contrast luminance noise reduction keeps. Higher keeps more, with a blotchier result. Range 0 to 100. Starts at the RAW decoder's own value. */
  LuminanceNoiseReductionContrast: number;
  /** How much colour detail colour noise reduction keeps at small edges. Higher keeps more, and more colour specks. Range 0 to 100. Starts at the RAW decoder's own value. */
  ColorNoiseReductionDetail: number;
  /** How evenly colour noise reduction smooths large blotches of colour noise. Range 0 to 100. Starts at the RAW decoder's own value. */
  ColorNoiseReductionSmoothness: number;
  /** 1 applies the lens corrections the file carries (distortion, vignetting, colour fringes at the edges); 0 shows the lens as it drew. Range 0 to 1. Default 1. */
  LensProfileEnable: number;
  /** Distortion: positive straightens barrel distortion (lines bowing out), negative pincushion. Range -100 to 100. Default 0. */
  LensManualDistortionAmount: number;
  /** Lens vignetting, on the whole frame before the crop: positive brightens the corners, negative darkens them. Range -100 to 100. Default 0. */
  VignetteAmount: number;
  /** Lens vignetting: how far from the centre it starts. Range 0 to 100. Default 50. */
  VignetteMidpoint: number;
  /** Removes purple fringes along high-contrast edges. Range 0 to 20. Default 0. */
  DefringePurpleAmount: number;
  /** Purple fringe removal: the lower end of the hues treated as fringe. Range 0 to 100. Default 30. */
  DefringePurpleHueLo: number;
  /** Purple fringe removal: the upper end of the hues treated as fringe. Range 0 to 100. Default 70. */
  DefringePurpleHueHi: number;
  /** Removes green fringes along high-contrast edges. Range 0 to 20. Default 0. */
  DefringeGreenAmount: number;
  /** Green fringe removal: the lower end of the hues treated as fringe. Range 0 to 100. Default 40. */
  DefringeGreenHueLo: number;
  /** Green fringe removal: the upper end of the hues treated as fringe. Range 0 to 100. Default 60. */
  DefringeGreenHueHi: number;
  /** Perspective: positive tilts the top away (straightens buildings shot from below), negative the bottom. Range -100 to 100. Default 0. */
  PerspectiveVertical: number;
  /** Perspective: positive turns the right side away, negative the left. Range -100 to 100. Default 0. */
  PerspectiveHorizontal: number;
  /** Perspective: turns the frame, clockwise positive. Range -10 to 10 degrees. Default 0. */
  PerspectiveRotate: number;
  /** Perspective: scales the corrected frame, to bring back what the correction pushed out or to trim empty corners. Range 50 to 150 %. Default 100. */
  PerspectiveScale: number;
  /** Perspective: positive stretches the frame vertically, negative horizontally. Range -100 to 100. Default 0. */
  PerspectiveAspect: number;
  /** Perspective: moves the corrected frame sideways. Range -100 to 100. Default 0. */
  PerspectiveX: number;
  /** Perspective: moves the corrected frame up or down. Range -100 to 100. Default 0. */
  PerspectiveY: number;
  /** Vignette: negative darkens the corners of the cropped frame, positive lightens them. Range -100 to 100. Default 0. */
  PostCropVignetteAmount: number;
  /** Vignette: how far from the centre it starts. Lower reaches further in. Range 0 to 100. Default 50. */
  PostCropVignetteMidpoint: number;
  /** Vignette: how soft its edge is. 0 is a hard edge. Range 0 to 100. Default 50. */
  PostCropVignetteFeather: number;
  /** Vignette: negative keeps it to the corners, like a rounded rectangle; 0 follows the frame's shape. Range -100 to 100. Default 0. */
  PostCropVignetteRoundness: number;
  /** Film grain strength. 0 is off; 10 to 30 is subtle, 40 and above is strong. Range 0 to 100. Default 0. */
  GrainAmount: number;
  /** Grain size: 0 is very fine, like slow film; 100 is coarse, like pushed fast film. Range 0 to 100. Default 25. */
  GrainSize: number;
  /** Grain roughness: 0 is even and smooth, 100 is clumpy. Range 0 to 100. Default 50. */
  GrainFrequency: number;
  /** Oscuru's own: the warm red glow film shows around bright highlights. 0 is off; 10 to 40 is typical. Range 0 to 100. Default 0. */
  HalationAmount: number;
  /** Oscuru's own: how far the halation glow spreads. Range 0 to 100. Default 30. */
  HalationRadius: number;
  /** Oscuru's own: how bright an area must be to glow. Higher keeps it to the brightest highlights. Range 0 to 100. Default 70. */
  HalationThreshold: number;
}

/** Relative to the rest of the photo; 0 is no change. Texture, sharpening, noise reduction and grain are not here: they apply to the whole photo. */
interface LocalSettings {
  /** Brightness of the area, in stops. Range -4 to 4 stops. Default 0. */
  LocalExposure2012: number;
  /** Contrast inside the area. Range -100 to 100. Default 0. */
  LocalContrast2012: number;
  /** Negative darkens the area's bright tones, positive brightens them. Range -100 to 100. Default 0. */
  LocalHighlights2012: number;
  /** Positive opens the area's dark tones, negative deepens them. Range -100 to 100. Default 0. */
  LocalShadows2012: number;
  /** Moves the area's white point: positive brightens its brightest tones, negative pulls them down. Range -100 to 100. Default 0. */
  LocalWhites2012: number;
  /** Moves the area's black point: negative deepens its darkest tones, positive lifts them. Range -100 to 100. Default 0. */
  LocalBlacks2012: number;
  /** Positive is warmer than the rest of the photo, negative cooler. Range -100 to 100. Default 0. */
  LocalTemperature: number;
  /** Positive is more magenta than the rest of the photo, negative greener. Range -100 to 100. Default 0. */
  LocalTint: number;
  /** Saturation inside the area. -100 removes its colour. Range -100 to 100. Default 0. */
  LocalSaturation: number;
  /** Turns every colour inside the area around the colour wheel by this many degrees: positive turns red toward yellow, yellow toward green, blue toward magenta. Range -180 to 180 °. Default 0. */
  LocalHue: number;
  /** Oscuru's own: evens out colour inside the area, pulling each hue toward the centre of the mask's colour range (`mask.color.hue`), so blotches of red and yellow on skin become one tone. 100 makes them all that hue. Needs a mask with a colour range. Range 0 to 100. Default 0. */
  LocalUniformity: number;
  /** Mid-size local contrast inside the area. Negative softens. Range -100 to 100. Default 0. */
  LocalClarity2012: number;
  /** Positive removes a veil inside the area, negative adds one. Range -100 to 100. Default 0. */
  LocalDehaze: number;
  /** Fine detail inside the area (skin pores, foliage). Negative smooths it. Range -100 to 100. Default 0. */
  LocalTexture: number;
  /** Sharpens the area; negative softens it. Range -100 to 100. Default 0. */
  LocalSharpness: number;
  /** Positive smooths grainy noise inside the area; negative takes away noise reduction. Range -100 to 100. Default 0. */
  LocalLuminanceNoise: number;
  /** The hue of a colour wash over the area (with LocalToningSaturation): 0 red, 60 yellow, 120 green, 240 blue. Range 0 to 360 °. Default 0. */
  LocalToningHue: number;
  /** How strongly the area is washed with LocalToningHue's colour, keeping its brightness. Range 0 to 100. Default 0. */
  LocalToningSaturation: number;
}

/** What a local adjustment changes: its own settings, and the photo's curves, HSL and colour grading, inside its mask. */
type LocalDevelopSettings = LocalSettings & Pick<DevelopSettings, "ToneCurvePV2012" | "ToneCurvePV2012Red" | "ToneCurvePV2012Green" | "ToneCurvePV2012Blue" | "HueAdjustmentRed" | "SaturationAdjustmentRed" | "LuminanceAdjustmentRed" | "HueAdjustmentOrange" | "SaturationAdjustmentOrange" | "LuminanceAdjustmentOrange" | "HueAdjustmentYellow" | "SaturationAdjustmentYellow" | "LuminanceAdjustmentYellow" | "HueAdjustmentGreen" | "SaturationAdjustmentGreen" | "LuminanceAdjustmentGreen" | "HueAdjustmentAqua" | "SaturationAdjustmentAqua" | "LuminanceAdjustmentAqua" | "HueAdjustmentBlue" | "SaturationAdjustmentBlue" | "LuminanceAdjustmentBlue" | "HueAdjustmentPurple" | "SaturationAdjustmentPurple" | "LuminanceAdjustmentPurple" | "HueAdjustmentMagenta" | "SaturationAdjustmentMagenta" | "LuminanceAdjustmentMagenta" | "SplitToningShadowHue" | "SplitToningShadowSaturation" | "ColorGradeShadowLum" | "ColorGradeMidtoneHue" | "ColorGradeMidtoneSat" | "ColorGradeMidtoneLum" | "SplitToningHighlightHue" | "SplitToningHighlightSaturation" | "ColorGradeHighlightLum" | "ColorGradeGlobalHue" | "ColorGradeGlobalSat" | "ColorGradeGlobalLum" | "ColorGradeBlending" | "SplitToningBalance">;

interface LocalChanges {
  mask?: Mask;
  settings?: Partial<LocalDevelopSettings>;
}

interface LocalAdjustment {
  name: string;
  mask: Mask;
  /** Only the settings it changes. */
  settings: Partial<LocalDevelopSettings>;
}

/**
 * Where a local adjustment applies. Positions are fractions of the frame as you see it (after the
 * crop), from its top-left corner: x to the right, y down. Crop first, then place masks: a later
 * crop does not move them with the picture.
 *
 * Choose areas in this order, cheapest first: (1) tap the thing with an ObjectArea (or use
 * SubjectArea or PeopleArea), which the phone segments precisely on its own; (2) shapes and tone,
 * colour or depth ranges, combined with `subtract` and `intersect` to remove what spills; (3) only
 * for what those cannot do, or to fix their edges, draw by hand with OutlineArea or BrushArea.
 *
 * The mask is built in this order: the areas joined (where they overlap it is as strong as the
 * strongest, never stronger), `intersect` (kept only inside each of those too), `subtract` (cut out),
 * `invert`, the `luminance`, `color` and `depth` ranges, `grow`, `refine`.
 */
interface Mask {
  /** One area, or several joined together. */
  area: MaskArea | MaskArea[];
  /** Areas cut out of the mask, e.g. a tree in front of the building you selected. */
  subtract?: MaskArea | MaskArea[];
  /** Areas the mask must also be in: keeps only the overlap. */
  intersect?: MaskArea | MaskArea[];
  /** Use everything outside the mask instead. Default false. */
  invert?: boolean;
  /**
   * Keep only these tones: display luminance from 0 (black) to 1 (white), with soft edges `feather`
   * wide (0 to 0.5, default 0.1). With `rank: true`, from and to are instead shares of the photo
   * ranked from its darkest pixel (0) to its brightest (1), as Lightroom's luminance ranges are:
   * { from: 0.8, to: 1, rank: true } is the brightest fifth of any photo.
   */
  luminance?: { from: number; to: number; feather?: number; rank?: boolean };
  /**
   * Keep only colours near this hue (0 red, 30 orange, 60 yellow, 120 green, 180 cyan, 240 blue,
   * 300 magenta), fading out beyond ±range/2 degrees (range 10 to 180, default 60). Greys are left out.
   */
  color?: { hue: number; range?: number };
  /**
   * Keep only what lies this far away: from 0 (the nearest part of the photo) to 1 (the farthest,
   * usually the sky), with soft edges `feather` wide (0 to 0.5, default 0.1). The phone estimates
   * depth from the photo alone, so the scale is relative and its edges are soft: look at
   * `photo.show("depth")` to choose from and to, and add `refine` for a crisp edge. For whatever
   * follows distance: haze, mist and atmosphere, a far background, a near foreground. For a change
   * that grows steadily from nothing at the nearest point to full at the farthest, as haze does:
   * { from: 0.5, to: 1, feather: 0.5 }. Water and glass that mirror the sky can read as far: cut
   * them out with `subtract`.
   */
  depth?: { from: number; to: number; feather?: number };
  /**
   * What `luminance` and `color` are measured on: "current" (default), the photo as it is before this
   * adjustment; or "original", the photo as developed before tone and colour. Use "original" when a
   * style or grade has made different things look alike.
   */
  measure?: "current" | "original";
  /** Grows (above 0) or shrinks (below 0) the mask's edge by this fraction of the frame's long edge, -0.05 to 0.05. Default 0. */
  grow?: number;
  /**
   * Snaps the mask's edge to the edges in the photo, 0 (off, default) to 1 (strongly). 0.3 to 0.6
   * turns a rough or soft mask into one that follows outlines such as roofs, branches or hair.
   */
  refine?: number;
}

/** Every area also takes `invert?: boolean`: true turns it inside out before it joins the mask (everywhere but the area). */
type MaskArea = (ObjectArea | SubjectArea | PeopleArea | SkyArea | RadialArea | LinearArea | FrameArea | OutlineArea | BrushArea) & { invert?: boolean };

/**
 * The object at these points, selected by Vision on the device: tap one or a few points on the thing
 * you mean ([x, y], 0 to 1), and points on what must not be part of it in `exclude` (13 points in all).
 * One point in the middle of a distinct object is usually enough; add a point on a part it missed,
 * or an exclude point on what it took that it should not. Check the result with photo.show("mask").
 */
interface ObjectArea { type: "object"; points: [number, number][]; exclude?: [number, number][]; }
/** The main subject or subjects, found by the phone's on-device image analysis. Empty when it finds none. */
interface SubjectArea { type: "subject"; }
/** Every person in the photo, found by the phone's on-device image analysis. Empty when there are none. */
interface PeopleArea { type: "people"; }
/**
 * The sky, found from the phone's depth estimate (what is at no distance from infinity and reaches the
 * top of the frame), its edge following branches and roofs. Empty when there is none.
 */
interface SkyArea { type: "sky"; }
/**
 * An ellipse. x, y: its centre (-0.5 to 1.5). width, height: its full size as fractions of the
 * frame's width and height (0.02 to 3). angle: degrees clockwise (-180 to 180, default 0).
 * feather: how soft the edge is, from 0 (hard) to 1 (fading from the centre, and a little past
 * the ellipse, as Lightroom's radial masks do); default 0.5.
 */
interface RadialArea { type: "radial"; x: number; y: number; width: number; height: number; angle?: number; feather?: number; space?: AreaSpace; }
/** A straight gradient: full strength at `from`, fading smoothly (as Lightroom's) to nothing at `to`; [x, y] points (-0.5 to 1.5). A sky: from [0.5, 0] to [0.5, 0.45]. */
interface LinearArea { type: "linear"; from: [number, number]; to: [number, number]; space?: AreaSpace; }
/**
 * What a radial or linear area's positions are fractions of: "frame" (default), the frame as it is
 * shown; "sensor", the whole photo as the camera's sensor held it, before it was turned upright,
 * cropped or straightened. Imported Lightroom masks use "sensor"; there a radial's angle turns
 * it as Lightroom does. Leave it out for areas you place yourself.
 */
type AreaSpace = "frame" | "sensor";
/** The whole frame: use it with `luminance`, `color` or `depth` to pick tones, colours or distances anywhere. */
interface FrameArea { type: "frame"; }
/**
 * A shape drawn by hand: its corners in order ([x, y], -0.5 to 1.5; 3 or more of them), filled.
 * feather: how soft its edge is, as a fraction of the frame's long edge (0 to 0.1, default 0.003).
 */
interface OutlineArea { type: "outline"; points: [number, number][]; feather?: number; }
/**
 * Brush strokes painted by hand: each stroke is the [x, y] points the brush passes through (one point
 * paints a dot; one or more strokes). size: the brush's diameter as a fraction of the frame's long edge
 * (0.002 to 0.5, default 0.03). feather: its soft edge, same units (0 to 0.1, default size / 4). Paint
 * fixes with it: join a stroke to add what a mask missed, or subtract one to remove what it took.
 */
interface BrushArea { type: "brush"; strokes: [number, number][][]; size?: number; feather?: number; }

/**
 * Order of operations: flips, then rotation, then straightening (which trims the frame so no empty
 * corners show), then the crop rectangle, given as fractions of that trimmed frame from its top-left corner.
 */
interface CropSettings {
  /** Left edge of the crop, 0 to 1. Default 0. */
  x: number;
  /** Top edge of the crop, 0 to 1. Default 0. */
  y: number;
  /** Width of the crop, 0.05 to 1. x + width must not exceed 1. Default 1. */
  width: number;
  /** Height of the crop, 0.05 to 1. y + height must not exceed 1. Default 1. */
  height: number;
  /** Straighten angle. Positive turns the photo clockwise. The frame is trimmed so no empty corners show. Range -45 to 45°. Default 0. */
  angle: number;
  /** Quarter turns clockwise. */
  rotation: 0 | 90 | 180 | 270;
  flipHorizontal: boolean;
  flipVertical: boolean;
}

interface EditingState {
  develop: DevelopSettings;
  local: LocalAdjustment[];
  crop: CropSettings;
  /** Only on a photo whose frames were kept. */
  frames?: FrameMerge;
  /**
   * A creative profile that came with a Lightroom preset, applied after the base rendering at
   * `amount` (1 as made). Its own `settings` (the look's sliders, as at amount 1) add to the
   * photo's, times `amount`. Only a style from a preset puts one on; `reset("profile")` takes it off.
   */
  profile?: { name: string; amount: number; tables?: string; settings?: Partial<DevelopSettings> };
}

/**
 * A saved style. `settings` are the Camera Raw settings it sets (all but the photo's own
 * exposure, white balance, sharpening and noise reduction); white balance travels as a shift
 * from each photo's own as-shot value. Applying it sets exactly these.
 */
interface SavedStyle {
  name: string;
  look: {
    settings: Partial<DevelopSettings>;
    temperatureShift: number;
    tintShift: number;
    local?: LocalAdjustment[];
    profile?: { name: string; amount: number; tables?: string; settings?: Partial<DevelopSettings> };
  };
}

/**
 * One way of merging a shot's frames: which frames, how they are lined up (`align`), how each
 * place is made from them (`combine`), and onto what grid (`scale`). Together these make
 * every kind of merge: less noise ("robust"), a long exposure ("mean"), passers-by removed
 * ("median"), light trails ("brightest"), a panning shot ("camera" on the subject with "mean").
 */
interface FrameWay {
  /**
   * The frame the picture is built on, counted from 1: its framing, its brightness and, with
   * "robust", its moment. To choose a moment (the frame where someone looks at the camera, or
   * before something walked in), look at the frames with `photo.show("frame")` and make that
   * one the base.
   */
  base: number;
  /** The frames that go into the picture, e.g. [1, 2, 4], or "all". The base must be among them. Leave out a frame that is blurred or spoiled. */
  use: number[] | "all";
  /**
   * How each place of the picture is made from the frames lined up there:
   *   "robust"    the base, with noise averaged away where the other frames agree with it;
   *               where something moved, the base alone. Its moment, frozen. The camera's own.
   *   "mean"      everything averaged: what moved blurs along its way, as in one long exposure
   *               (silky water, streaked clouds, a crowd dissolved into a haze).
   *   "median"    what most frames agree on: people or cars that passed through are gone. Each
   *               place must be empty in more than half of the frames used.
   *   "brightest" what stayed put, with every bright thing that moved drawn along its way (car
   *               lights, fireworks, stars).
   * "mean", "median" and "brightest" only do much when something moved between the frames:
   * frames taken some time apart (see `after` in `list()`); back to back, little moves.
   * Setting it also sets `align` to what suits it, unless `align` is given too.
   */
  combine: "robust" | "mean" | "median" | "brightest";
  /**
   * How the frames are lined up with the base:
   *   "tiles"  each small part on its own, so everything that can be matched is: the hand's
   *            movement, and what moved a little in the scene. With "robust".
   *   "camera" each frame as a whole, by how the camera moved: what moved in the scene keeps
   *            its own movement (to blur, remove or draw). With "mean", "median" and "brightest".
   *   "none"   as taken: a camera on a tripod, or to keep the camera's own movement.
   */
  align: "tiles" | "camera" | "none";
  /**
   * With align "camera", follow one part of the frame instead of the whole: it stays where it
   * is in the base, and everything else moves around it. With "mean", a panning shot (the car
   * or runner sharp, the background streaked along its way); with the stars, the sky held
   * still and the ground blurred. Fractions of the frame as `photo.show("frame")` shows it
   * (before any crop or turn), from its top-left. Null follows the whole frame.
   */
  alignOn: { x: number; y: number; width: number; height: number } | null;
  /**
   * 1, the sensor's own size. Merging onto a finer grid (2) is turned off for now: the
   * phone's RAW decoder gives up on pictures that large.
   */
  scale: 1;
  /**
   * For "robust", "median" and "brightest": how readily a difference counts as something
   * that moved, 0 to 1 (default 0.5). Lower averages more: less noise, at the risk of faint
   * ghosts. Higher keeps more apart: no ghosts, more noise around what moved.
   */
  caution: number;
}

/** How a shot's frames are merged: the picture as a whole, and parts of it merged another way. */
interface FrameMerge extends FrameWay {
  /**
   * Parts of the picture merged their own way, each through a mask (as for a local adjustment),
   * later ones over earlier ones: the water blurred while the people stay frozen, or one face
   * from another frame (`base` and `use` of that frame alone). An area starts from the
   * picture's own way and changes what it names; it is brought to the picture's size (its
   * own `scale` is the picture's). At most 3.
   */
  areas: Array<Partial<FrameWay> & { mask: Mask }>;
}

/** One frame of a shot. */
interface FrameInfo {
  /** Its number, counted from 1 in the order taken. */
  frame: number;
  /** The exposure it was taken at: time in seconds, and ISO. */
  time: number;
  iso: number;
  /**
   * The light it took, in stops against the first frame. All 0 for a plain shot. In a bracket
   * some are darker (they hold the highlights the others blew) and some brighter (they hold
   * cleaner shadows): merged, each counts for as much as the light it took, and the picture has
   * the base frame's brightness.
   */
  stops: number;
  /** When it was taken, in seconds after the first. */
  after: number;
  /** How much fine detail it holds, 0 to 1, against the sharpest frame: low means blurred by movement. */
  sharpness: number;
  /** The share of it that is blown, 0 to 1. */
  blown: number;
  /** How far the camera had moved from the base of the camera's own merge, in pixels. */
  shift: number;
  /** The share of it that differs from that base by more than noise, 0 to 1: what moved, or blur. */
  differs: number;
  /** Whether it goes into the picture as merged now, and whether it is its base. */
  used: boolean;
  base: boolean;
}

/** What merging found. */
interface FrameMergeReport {
  /** How many frames went into the picture. */
  merged: number;
  /** For each frame used other than the base: how far the camera had moved from the base, in pixels, and the share of it that differs from the base by more than noise. */
  frames: Array<{ frame: number; shift: number; differs: number }>;
  /**
   * How many stops above white the merged picture holds, when the frames used include ones
   * darker than the base (a bracket): highlights the base blew are there to bring back, with
   * a lower exposure or highlights, or a local adjustment over them.
   */
  highlightStops: number;
}

interface ImageMetadata {
  fileName: string;
  /** Uniform type identifier, e.g. "com.adobe.raw-image" or "public.jpeg". */
  typeIdentifier: string;
  /** RAW files have real highlight and white-balance latitude; JPEG/HEIC have little. */
  isRaw: boolean;
  /** Full-resolution size in pixels, upright, before cropping. */
  width: number;
  height: number;
  /** White balance recorded by the camera (6500 K, tint 0 for non-RAW files). */
  asShot: { temperature: number; tint: number };
  make?: string;
  model?: string;
  lens?: string;
  iso?: number;
  /** Shutter time in seconds. */
  exposureTime?: number;
  aperture?: number;
  focalLength?: number;
  focalLength35mm?: number;
  dateTaken?: string;
  /**
   * Only when the photo was taken zoomed between two lenses: the crop that framing gave, which its
   * settings start with. The whole frame is still in the file: widen the crop to zoom out.
   */
  framedInCamera?: { x: number; y: number; width: number; height: number };
  /**
   * Only when the camera averaged several RAW frames into this file: how many. Its noise is lower
   * than its ISO suggests, by the square root of this (16 frames: a quarter), so it needs less
   * noise reduction than a single frame at that ISO, often none.
   */
  frames?: number;
  /** Whether those frames were kept beside the photo, so that they can be merged another way (`photo.current.frames`). */
  framesKept?: boolean;
}

/** Measured on a small rendering of the photo: display-referred sRGB values. */
interface Histogram {
  bins: 256;
  /** Fraction of pixels per bin, from black (index 0) to white (index 255). Each array sums to 1. */
  luminance: number[];
  red: number[];
  green: number[];
  blue: number[];
  /** Fraction of pixels with at least one channel at the top of the range. */
  highlightClipping: number;
  /** Fraction of pixels with every channel at the bottom of the range. */
  shadowClipping: number;
}

/** Measured on a small rendering of the photo. All values are 0 to 1 unless noted. */
interface ImageStatistics {
  /** Size of the bitmap that was measured (small). */
  width: number;
  height: number;
  meanLuminance: number;
  medianLuminance: number;
  /** Luminance below which that percentage of pixels fall. */
  percentiles: { p1: number; p5: number; p25: number; p50: number; p75: number; p95: number; p99: number };
  /** Standard deviation of luminance. */
  contrast: number;
  /** p99 − p1. */
  dynamicRange: number;
  averageSaturation: number;
  meanRGB: [number, number, number];
  /** Channel mean minus the mean of all three: positive red and negative blue is a warm cast. */
  colorCast: { red: number; green: number; blue: number };
  highlightClipping: number;
  shadowClipping: number;
  clippedChannels: { red: number; green: number; blue: number };
  /** Mean luminance of a 3×3 grid: zones[row][column], row 0 is the top. */
  zones: number[][];
  /** Share of pixels that are clearly of each colour, plus the near-neutral share. */
  colorDistribution: Record<ColorRange | "neutral", number>;
}

/**
 * Errors. Invalid settings throw a RangeError whose message names the setting and its valid range,
 * e.g. "set.Exposure2012 must be between -5 and 5, got 9". Unknown setting names throw too.
 * An uncaught error discards everything the script changed.
 *
 * Rendering order. Exposure, white balance, noise reduction and sharpening act on linear scene
 * data (inside the RAW decoder for RAW files). RAW files then get Oscuru's base curve: the light
 * as measured up to 0.75 of white, then a smooth roll-off so highlights compress instead of
 * clipping. No other tone curve, contrast or local tone mapping is applied for you, so an
 * unedited RAW looks flat and true to the scene. Then: local highlight/shadow recovery, clarity and
 * texture, the tone stage (dehaze, blacks/whites, contrast, curves), the colour stage (HSL,
 * vibrance, saturation, grading), halation, geometry, local adjustments, vignette, grain.
 */
