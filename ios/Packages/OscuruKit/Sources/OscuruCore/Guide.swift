import Foundation

/// What `photo.guide(topic)` gives the assistant: short notes on how experienced photographers,
/// retouchers and colourists develop particular kinds of picture, and a few worked examples.
/// They are read on demand, as a script's result, so the system prompt stays short and its cache
/// whole; only the list of topics is in the API's documentation.
///
/// The notes are Oscuru's own words, written in the units of the `photo` API. What they say comes
/// from what working photographers teach for free (methods and principles, never their text),
/// gathered in December 2026: skin and portrait light (Gerard Needham, Kristina Sherk, Gareth Evans,
/// Pye Jirsa), landscape (Michael Scott, Andy Mumford, Thomas Heaton, Simon Baxter), stage light
/// (Shannon Shumaker, Todd Owyoung), night skies, iPhone RAW noise (Lux), film stocks (Kodak's
/// datasheets, Fuji X Weekly), and the PIXLS.US Play Raw forum.
public enum Guide {
    public struct Note: Sendable {
        /// What a script passes to `photo.guide`.
        public let topic: String
        /// One line on when to read it, for the list of topics.
        public let about: String
        public let text: String
    }

    /// A worked example: a request, and a script that answers it, with its reasons in comments.
    public struct Example: Sendable {
        public let title: String
        public let code: String
    }

    public static let examples: [Example] = [
        Example(
            title: "A natural portrait: true skin, and the person lifted from the background without global contrast",
            code: """
                const doc = photo.current;
                const g = doc.getState().global;
                const clamp = (v) => Math.max(-100, Math.min(100, v));
                // Hold the bright skin and open the shadows a little. No global contrast: midtone contrast is what makes skin harsh.
                doc.adjust({ highlights: clamp(g.highlights - 25), shadows: clamp(g.shadows + 10), vibrance: clamp(g.vibrance + 10) });
                // The skin looked pink and blotchy: in the skin alone, red turned a little toward orange (positive hue),
                // orange a touch quieter and lighter, and its hues pulled a little together. The rest of the photo keeps its colour.
                doc.local.set("skin", {
                  mask: { area: { type: "people" }, color: { hue: 25, range: 60 } },
                  adjust: { uniformity: 20 },
                  hsl: { red: { hue: 8, saturation: -6 }, orange: { saturation: -5, luminance: 8 } },
                });
                // A warm subject on a cooler ground: the background a little darker and cooler.
                doc.local.set("background", {
                  mask: { area: { type: "people" }, invert: true, refine: 0.4 },
                  adjust: { exposureEV: -0.4, temperature: -8 },
                });
                // Soft light on the face, kept inside the person. Negative clarity smooths skin; there is no local texture.
                doc.local.set("face", {
                  mask: { area: { type: "radial", x: 0.5, y: 0.33, width: 0.28, height: 0.32, feather: 0.8 }, intersect: { type: "people" } },
                  adjust: { exposureEV: 0.2, clarity: -15 },
                });
                // Check the mask, and judge the skin up close, not in the whole frame.
                photo.show("mask", { mask: "background" });
                photo.show("current", { region: { x: 0.35, y: 0.18, width: 0.3, height: 0.3 } });
                """),
        Example(
            title: "A singer under a blue LED wash: the face reads close to white, the blue stays but glows instead of going neon",
            code: """
                const doc = photo.current;
                const g = doc.getState().global;
                const clamp = (v) => Math.max(-100, Math.min(100, v));
                // Warm the white balance until the face looks right. The wash stays blue: that is the light people saw.
                doc.adjust({ temperature: Math.min(25000, g.temperature + 1500), highlights: clamp(g.highlights - 40), blacks: clamp(g.blacks - 15) });
                // Blue brighter rather than more saturated, and purple quieter.
                doc.hsl.adjust("blue", { saturation: -30, luminance: 20 });
                doc.hsl.adjust("purple", { saturation: -20 });
                // A little warmth back into the shadows, for skin.
                doc.grading.set("shadows", { hue: 55, saturation: 0.06 });
                // Blown stage lights softened, in the brightest tones only.
                doc.local.set("lights", {
                  mask: { area: { type: "frame" }, luminance: { from: 0.85, to: 1, feather: 0.1 } },
                  adjust: { dehaze: -25, highlights: -20 },
                });
                // Colour noise away, luminance noise only partly, a little sharpening.
                doc.detail.set({ colorNoiseReduction: 45, noiseReduction: 25, sharpening: 15 });
                photo.show("current", { region: { x: 0.3, y: 0.15, width: 0.4, height: 0.4 } });
                """),
        Example(
            title: "Street black and white with a dark sky, as through a red filter",
            code: """
                const doc = photo.current;
                const g = doc.getState().global;
                // The mix comes first: HSL runs before saturation, so these act as colour filters on the greys.
                // Blue and aqua down for a dark sky and bright clouds; red and orange up a little for skin.
                doc.hsl.adjust("blue", { luminance: -60 });
                doc.hsl.adjust("aqua", { luminance: -30 });
                doc.hsl.adjust("red", { luminance: 20 });
                doc.hsl.adjust("orange", { luminance: 15 });
                // Then the conversion, a true black, and contrast shaped with the curve.
                doc.adjust({ saturation: -100, blacks: Math.max(-100, g.blacks - 20) });
                doc.curves.set("rgb", [[0, 0], [0.25, 0.2], [0.5, 0.5], [0.75, 0.8], [1, 1]]);
                // Burn everything but the subject a little, to lead the eye.
                doc.local.set("edges", { mask: { area: { type: "subject" }, invert: true }, adjust: { exposureEV: -0.35 } });
                // Grain reads as film; judge it zoomed in.
                doc.grain.set({ amount: 25, size: 35, roughness: 60 });
                photo.show("current", { region: { x: 0.35, y: 0.35, width: 0.3, height: 0.3 } });
                """),
    ]

    public static let notes: [Note] = [
        Note(
            topic: "skin",
            about: "skin tones in any photo of people",
            text: """
                Skin goes wrong in hue before anything else. Set white balance first, on the skin, then move red and orange a little toward where the skin should sit: positive hue turns red toward orange and orange toward yellow, negative the other way. Take a little saturation out of orange and add a little luminance for clean, soft skin. Midtone contrast and clarity are what make faces harsh: keep them off skin, and smooth with negative clarity in a mask on the person, never so far that it looks like plastic; a touch of fine grain helps. Vibrance protects skin, saturation does not. Blotchy skin (red patches, yellow or green casts in places) is evened inside a people mask narrowed to the skin's colour (mask.color around 25, range 40 to 60): `uniformity` pulls its hues together, as retouchers do in Capture One's skin tone tool; a little goes a long way, and lips and eyes should keep their colour. Any grade moves skin first: after one, look at a face up close, and if the skin has gone off, correct it inside a people mask, with that mask's own hue, hsl or grading, so the rest of the photo keeps its look. When skin is off across the whole photo rather than in one range, calibration moves it more smoothly than HSL: a little positive redHue takes pink skin toward a natural warmth, a little negative redSaturation calms it. Different skins and different lights want different amounts; match the person, not a template.
                """),
        Note(
            topic: "portrait",
            about: "lighting and separating a person: dodge and burn, background, eyes",
            text: """
                A person stands out through many small local moves, not one large global one. Choose a base first: matte (highlights held, blacks lifted) or editorial (cleaner whites, more midtone separation), then light the person locally. The usual moves: the background a little darker, and often a little cooler, through a people or subject mask inverted; a soft radial of light on the face, kept inside the person with intersect; the brightest skin dodged through a luminance range so only what is already lit gets brighter; edges and corners burnt down with radials rather than the global vignette. Each move is small (a fraction of a stop); together they shape the face as light would. Eyes are small: brighten them only with a tiny radial on each and check it up close. Check every mask's edge at hair and shoulders.
                """),
        Note(
            topic: "landscape",
            about: "landscape, nature and cityscape: light, depth, skies, greens",
            text: """
                Landscape pros make two or three gentle global moves and do the rest locally, shaping light to lead the eye: darken edges and foreground, put light back on the subject. White balance is the light as it was remembered, not neutral by default. Skies change gradually from the horizon up (a linear area, intersected with a luminance range if the horizon is not straight), never as one flat block. Depth comes from keeping or adding haze with distance: a depth range from about 0.5 to 1 with a wide feather, with negative dehaze or a little lift there, while the foreground stays crisp. Warm a sunset in the highlights (grading, or the red and blue curves) rather than warming the whole photo. Greens are rarely as yellow or as saturated as they look in a flat RAW: pull yellow and green saturation down, and shift them a little. Clarity, dehaze and saturation in a landscape are usually best kept local; soft, misty scenes should stay soft.
                """),
        Note(
            topic: "backlight",
            about: "the sun in the frame, bright skies with dark subjects, high contrast scenes",
            text: """
                In a high contrast scene, decide what has to hold detail and let the rest go. A sun, or a sky right around it, that has clipped should be clean white, not dragged down to a flat grey: pulling every highlight back is what makes the HDR look. Recover what still holds detail with negative highlights and a lower white point, and open the subject with shadows or a local exposure on it, but keep it darker than the sky behind it: a backlit subject as bright as the light behind it looks pasted in. Keep a sunlit part brighter than a shaded one. When the shot's frames were kept as a bracket, the darker frames hold highlights the base blew (see `highlightStops` from `frames.merge`). Watch for halos where the bright sky meets a dark edge.
                """),
        Note(
            topic: "mixed-light",
            about: "concerts, stage and LED light, street lights, mixed indoor light",
            text: """
                Decide which light is white, usually the one on the subject's face, and let the others keep their colour: people saw them. Warm sodium street lights stay warm; a blue stage wash can stay blue. When one colour of LED floods everything, raise that colour's luminance rather than its saturation, so it glows instead of going neon, and bring a little warmth back into the shadows with grading for skin. Soften blown lights with negative dehaze and highlights inside a mask limited to the brightest tones. A local warm or cool shift fixes one area lit differently from the rest; where one light has stained one thing (a green cast from foliage on a face, a magenta LED on a wall), a mask on it with a colour range and its own hue, hsl or grading takes the cast out there alone. If the true colour of the light cannot be known, say so and choose a look. If the colour cannot be saved, black and white is the classic answer: offer it.
                """),
        Note(
            topic: "night",
            about: "night scenes, cities after dark, the night sky and stars",
            text: """
                Night should look like night. Lift exposure only as far as the subject needs; keep the blacks deep, let the sky stay dark, and let lights be bright against it. A starry sky wants contrast, a little positive dehaze, a cool white balance (around 4000 to 4500 K reads as night) and a light vignette. Glow from towns along the horizon: darken it through a gradient from the horizon, limited to the brighter tones, rather than lowering the whole photo. Warm street and window lights can stay warm against a cooler sky. When the shot's frames were kept, merging them is the best noise reduction there is; aligned on the sky with "mean", stars stay sharp while the ground blurs, and "brightest" draws trails. Then add noise reduction (see "noise") with the photo zoomed in.
                """),
        Note(
            topic: "noise",
            about: "noise reduction and sharpening, above all on small-sensor phone RAW",
            text: """
                A RAW opens with no noise reduction and no sharpening. On a phone sensor, colour noise (blotches of colour in the dark areas) is the ugly part: take it away generously with colour noise reduction. Luminance noise reads more like grain and costs detail to remove: reduce it only partly, to about where it stops being distracting, more for a face than for a texture. Sharpen last, modestly, after noise reduction; sharpening noise makes it worse. Opening the shadows raises noise, so judge both up close with photo.show and a region, at a normal viewing size. A photo whose frames were merged is much cleaner than its ISO suggests: look before reaching for noise reduction. Film grain over a cleaned photo can look better than leftover noise.
                """),
        Note(
            topic: "black-and-white",
            about: "converting to black and white, and finishing it",
            text: """
                Black and white is a mix of colours into greys. Set the mix first, as colour filters would, with HSL luminance per colour: HSL runs before saturation, so its luminance becomes the grey of each colour. Blue and aqua down for a dark sky and bright clouds (a red filter); green and yellow up for bright foliage (a green or yellow filter); orange up a little for skin. Then saturation −100. Then set a true black and a clean white where the picture has them, and shape contrast with the curve; separation between tones that were different colours matters more than overall contrast. Burn the edges and dodge the subject locally to lead the eye. Grain suits black and white; colour noise does not show, but luminance noise does.
                """),
        Note(
            topic: "film",
            about: "film looks and named stocks (Portra, Kodachrome, CineStill, Tri-X)",
            text: """
                A film look is a handful of decisions: white balance intent; a curve with a soft toe (blacks lifted a little or rolled) and a soft shoulder (highlights rounded, rarely clipped); two to four colour moves that give the stock its signature (calibration is where many start: blueSaturation up for the rich, clean colour of slide and cinema film, redHue and greenHue a little positive for warmer skin and cooler foliage, a little shadowTint for a stock's green or magenta shadows); a split of tints between shadows and highlights; and texture, grain and sometimes halation. Portra 400: warm and gentle, natural skin first, moderate saturation, soft contrast, very fine grain; it can drift toward green and wants warm light. Kodachrome: rich, contrasty, deep reds and blues, dense blacks, warm highlights. CineStill 800T: tungsten balanced, so cool and teal in daylight shadows; red-orange halation around every point of light. Tri-X: classic black and white, contrasty with visible grain, deep blacks. Make the look on the photo in front of you, and judge it against what the stock is known for, not against fixed numbers.
                """),
        Note(
            topic: "cinematic",
            about: "cinematic grading, teal and orange, a graded look",
            text: """
                Colourists set contrast before colour: decide the curve (how deep the blacks, how soft the highlights roll off) and the exposure balance, then grade. A cinematic look usually holds back the extremes, with a gentle S in the middle, softer highlights and blacks that are not crushed, and colour that is a little more restrained than life. Teal and orange works because skin sits in the orange: the shadows and background go toward its complement, teal, while skin moves little. Push the shadows' tint, not the skin's; check faces up close, and if the skin has gone off, bring it back inside a people mask with that mask's own hue or hsl. A grade can also be local: the background graded through an inverted people mask leaves skin alone. One clear colour idea reads as graded; many read as a mess.
                """),
        Note(
            topic: "examples",
            about: "three worked scripts with their reasons: a portrait, a concert, a black and white",
            text: examples.map { "\($0.title):\n\n```js\n\($0.code)\n```" }.joined(separator: "\n\n")
                + "\n\nThe amounts are for those photos; yours come from looking at the one in front of you."),
    ]

    /// The list `photo.guide()` gives with no topic.
    public static var index: String {
        "Topics, for photo.guide(topic):\n" + notes.map { "- \($0.topic): \($0.about)" }.joined(separator: "\n")
    }

    /// The note for a topic, matched without regard to case or spaces; nil when there is none.
    public static func note(_ topic: String) -> Note? {
        let wanted = topic.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: " ", with: "-")
        return notes.first { $0.topic == wanted } ?? notes.first { $0.topic.replacingOccurrences(of: "-", with: "") == wanted.replacingOccurrences(of: "-", with: "") }
    }
}
