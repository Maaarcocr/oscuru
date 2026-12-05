# Oscuru, in HTML

A copy of the app's screens, for the promotional video: each one drawn by the browser to match the
App Store screenshot of it pixel for pixel, at the iPhone's own resolution (the 6.9-inch iPhone,
440 x 956 points, 1320 x 2868 pixels). Nothing works; everything is where the app puts it.

| Screen (`?screen=`) | What it is | Screenshot |
| --- | --- | --- |
| `home` | Home | `01-home` |
| `edit` | A photo's conversation | `02-edit` |
| `steps` | The steps, on a sheet | `03-steps` |
| `viewer` | A version, full screen | `04-version` |
| `new-style` | Making a style | `05-new-style` |
| `style` | The style made | `06-style` |
| `apply-style` | Putting a style on photos | `07-apply-style` |
| `styled` | Home, the style put on | `08-styled` |
| `camera` | The camera | `09-camera` |
| `camera-dial` | The camera, a dial open | `10-camera-dial` |
| `credits` | Credits | `11-credits` |

## Using it

```sh
cd promo/mockup
./fetch-fonts.sh                 # Apple's SF Pro and SF Pro Rounded, into fonts/ (not in git)
python3 -m http.server 8000      # then open http://localhost:8000
```

`index.html` shows every screen side by side. `?screen=edit` shows one alone, at 440 x 956 CSS
pixels; add `&scale=3` and make the window 1320 x 2868 to have it drawn at the iPhone's pixels (the
page is zoomed, so lines and text fall on the same pixels as on the phone). To record, open a
screen at `scale=3` in a window of that size, or capture every screen as PNGs:

```sh
node tools/capture.cjs renders/            # needs Playwright and its Chromium
python3 tools/compare.py renders/ CAPTURES/en diffs/   # against the App Store screenshots
```

For motion, animate elements with `transform` (or `opacity`): the page places pictures and
symbols with the `translate` and `scale` properties, which are separate from it.

## How it is made

- **Pictures and glass are the app's own.** Photos, thumbnails, Liquid Glass buttons and sheets,
  the histogram and the shutter are cut out of the App Store screenshots (`tools/extract.py`, run
  on the `app-store-captures` artifact of the App Store screenshots workflow), with any text or
  symbol on them painted out. So the glass is exactly the system's, over what it was over. The
  camera dial is kept as the app drew it, its marks and numbers included, and so are the green
  checks on the steps sheet, whose vibrancy CSS cannot reproduce, and what shows beyond the
  rounded bottom corners of a full-height sheet.
- **Text is drawn by the page,** in SF Pro at the system's text styles (sizes, weights, leading),
  with Apple's tracking for each size from the font's own table, SF Pro Rounded where the app uses
  it, tabular figures where it asks for them, and SF Pro's aperture sign for "ƒ". Every line's
  baseline is set to the screenshot's (`--b`), and `mockup.js` measures and moves each one there.
- **Symbols are SF Symbols,** taken from SF Pro (they are glyphs of the font) as SVG by
  `tools/icons.py`, each at the weight that matches the screenshot as Chrome draws it.
- **What iOS does is done the same way:** continuous ("squircle") corners, and where they do not
  fit across a short side (message bubbles), the continuous curve along the long sides and half
  circles at the ends, as measured on the app's bubbles; the screen behind a sheet dimmed and its
  tint greyed, with the glass over it taken from the screenshot (iOS draws it again, darker); a
  sheet drawn at 424/440 of its size (CSS `zoom`); secondary words on glass added to what is behind
  them (vibrancy, as `mix-blend-mode: plus-lighter`).

What remains different is how text is antialiased: Core Text and Chrome's rasteriser do not draw
the edges of letters alike, so the edges of words differ by a few levels. On screens with little
text the mean difference from the screenshot is under 0.1 of 255; on the screens of conversation
it is under 0.8.

The SF fonts and SF Symbols are Apple's, licensed for mock-ups of apps for Apple's platforms; they
are fetched from Apple, not kept here.
