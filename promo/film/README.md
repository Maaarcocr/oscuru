# Oscuru :30

A thirty-second spot for Oscuru: the lemon of the app's icon coming out of the dark as a lens,
opening onto the camera, a shot, and the conversation that develops it. Everything is made here
from code: the frames with Skia and numpy, the phone's screens by the browser from the HTML mock-up
(`../mockup`), and the sound synthesised. The photo's edit is rendered by the app's own engine.
Nothing in it is generated imagery.

| | |
| --- | --- |
| Length | 30.03 s: 720 frames at 23.976 fps (24000/1001) |
| Picture | 1920 x 1080, progressive, BT.709, drawn at 3840 x 2160 and brought down |
| Sound | 48 kHz, 24-bit stereo, -24 LKFS integrated, true peaks under -2 dBTP (ATSC A/85) |
| Masters | `build/Oscuru-30-ProRes422HQ.mov` (ProRes 422 HQ, 10-bit 4:2:2, PCM) for broadcast; `build/Oscuru-30.mp4` (H.264 High, AAC 320k) for the web; `build/Oscuru-30-review.mp4` (H.264, about 15 Mbit/s) to pass around |

## The film

**Idea.** Every photograph starts as an aperture. Oscuru's is a lemon. The film opens on the
icon alone, as a lens: its blades close to the lemon's opening, the sea and the leaf come up, and
it opens onto the world, which turns out to be the camera's viewfinder. One press, one sentence,
and the photo is developed; then we see, slowly, what it was and what it is. Two supers carry the
whole message, and they join on the end card: **Shoot RAW.** **Say the rest.**

| # | Shot | Frames | Seconds | What happens |
| --- | --- | --- | --- | --- |
| 1 | Lens | 0–30 | 0.0–1.3 | Out of the dark, the lemon's rind comes up round a lens: a stepped black barrel, coated glass, a window's reflection in it. A light runs round the rind (10–52), and the reflections in the glass go round with it. Dust drifts through the light. |
| 2 | Iris | 30–84 | 1.3–3.5 | Its blades close in, turning, and seat at the lemon's opening with a small give. At 82 the lemon is complete and its four-note motif rings, and a soft light crosses it (76–102). |
| 3 | Logo | 84–124 | 3.5–5.2 | The blue of the sea comes up behind it (58–104) and the leaf unfurls (74–100): the icon. |
| 4 | Through | 124–176 | 5.2–7.3 | The aperture opens all the way onto the mountains, and we fly through it. |
| 5 | Camera | 176–266 | 7.3–11.1 | Pull back: the mountains are the viewfinder of the camera, on a phone held sideways, lit from the left, with a light behind it. The histogram, ƒ1.8 · 1/1250 · ISO 80 and the lenses are all live. **Shoot RAW.** A touch lands on the shutter on a beat (234), the viewfinder blinks (235), and the shot lands beside the shutter (246). |
| 6 | Turn | 266–314 | 11.1–13.1 | The phone turns upright, and the shot opens into its conversation. |
| 7 | Ask | 314–404 | 13.1–16.9 | Close on the composer, the top of the phone falling out of focus. The field is tapped (328). "Make it cinematic and bring back the sky" is typed and sent (388). **Say the rest.** |
| 8 | Work | 404–500 | 16.9–20.9 | The assistant looks, takes two steps ("Starting with a cinematic grade: cool shadows, warm light." "Now the sky: deeper and bluer above the peaks, with a mask that leaves the rock and the snow alone."), and answers. The photo on the card is developed with each step. |
| 9 | Before and after | 500–636 | 20.9–26.5 | We push into the photo until it fills the frame, as it is now (502–536). A line crosses it from the right and leaves it as it was (538–552), named BEFORE in its corner, and holds there. Then the line crosses back, slowly (571–607), and leaves it as it is now, AFTER, held until the end card. |
| 10 | End card | 636–720 | 26.5–30.0 | The blades close over the photo to the lemon of the icon (636–660), and a light crosses it. **Oscuru** rises letter by letter (668), then *Shoot RAW. Say the rest.* (677), with space reserved beneath for the App Store badge. |

The legal super "Screen images simulated. Sequences shortened." is on screen from 176 to 504,
from the camera's first frames until the push into the photo begins, on two lines at the bottom
left. It fades out then because the phone sweeps across its place.

A soft dot shows each touch: the shutter (234), the field (328) and Send (388).

All of the timing lives in `tools/timeline.py`. The compositor, the sound and the screen recording
all read it from there, so a cue moved there moves everywhere.

### Cue sheet

The score is a temp track. It is the brief for a composer: their score replaces it on these cues.
The film's tempo is **119.88 BPM**, a beat every 12 frames, with the first downbeat at frame 175,
where the world arrives. Key of D.

| Frame | Time | Cue |
| --- | --- | --- |
| 0 | 0:00.00 | Low drone, D and A. |
| 6 | 0:00.25 | A pad swells as the lens comes out of the dark. |
| 10–52 | 0:00.42 | A thin air goes round with the light on the rind, left to right, and a glassy tone. |
| 76 | 0:03.17 | A high air as the light crosses the finished lemon. |
| 30–84 | 0:01.25 | The blades close: a soft mechanical turn, a detent at each fifth of the way (48, 54, 60, 66) and the last as they seat (79). |
| 74 | 0:03.09 | **Sonic logo**: D5 A5 F#5, then D6, plucked; the lemon complete at 82. A soft brush for the leaf. |
| 124–176 | 0:05.17 | A rush builds through the aperture. |
| 175 | 0:07.30 | Bar 1 (D): sub drop and the low hit as the world arrives. Half-time kick, bass, wind. |
| 223 | 0:09.30 | Bar 2 (Bm). |
| 234–235 | 0:09.76 | **Shutter**, on the beat. |
| 246 | 0:10.26 | Chime as the shot lands. |
| 271 | 0:11.30 | Bar 3 (G): the kick holds back for the turn; whooshes for the turn (266) and the zoom (274). |
| 319 | 0:13.30 | Bar 4 (A): the arpeggio starts. |
| 328 | 0:13.68 | A tap on the field. |
| 340–384 | 0:14.18 | Key taps, one on each typed letter. |
| 367 | 0:15.31 | Bar 5 (D): four on the floor, hats. |
| 388 | 0:16.18 | Send whoosh. |
| 401–488 | 0:16.73 | Working ticks; a chime at each step (428, 458) and when it's done (488). |
| 415, 463 | 0:17.31 | Bars 6 (Bm) and 7 (G). |
| 502 | 0:20.94 | Into the photo: the drums drop out and a whoosh carries us in. |
| 511 | 0:21.31 | Bar 8 (A): the score breathes in, the A chord swelling under a rising cymbal. |
| 535 | 0:22.31 | It lands on D as the photo fills the frame. |
| 538–571 | 0:22.44 | The line crosses from the right (a whoosh, right to left) and the colour goes, and the score with it, to a muffled B minor. |
| 571–607 | 0:23.82 | The line crosses back, slowly, left to right: A rises under it with a cymbal and the kick coming back. |
| 607 | 0:25.32 | **As it is now, on D**, on the beat: kick, crash, sub, the full chord. The arpeggio and the hats carry on to the end card. |
| 636–660 | 0:26.53 | The lemon closes on G: the detents again, faster (646–658), and the high air as the light crosses it. |
| 660 | 0:27.53 | **Sonic logo** again, fuller, over the full D chord held to the end, with a sub drop; the wordmark at 668. |
| 704–720 | 0:29.36 | Fade to silence. |

The score ducks a little under each kick, and the mix is gently saturated as a whole, which is
what holds the score and the effects together. The stems are `build/audio/music.wav` and
`build/audio/effects.wav` (as synthesised), and their mix is `build/audio/mix.wav`. `master.sh`
turns the mix into `build/audio/master.wav`.

## Making it

Needs Python 3 (numpy, opencv-python, Pillow, skia-python), Node with Playwright and its Chromium,
and ffmpeg. It was made with skia-python 144.1, numpy 2.5, OpenCV 5.1, Pillow 13, Node 22 and
ffmpeg 6.1.

```sh
cd promo/film
./fetch-fonts.sh                     # Inter, for the supers and the end card (not in git)
../mockup/fetch-fonts.sh             # SF Pro, for the phone's screens (not in git)
tools/fetch-edit.sh                  # optional: the engine's latest renders of edit/ into photos/ (needs gh)
python3 tools/photos.py              # the photo as the app edited it, at full size: build/photos
python3 tools/timeline.py            # the screen's states: build/ui-states.json
node tools/ui.cjs build/ui-states.json build/ui 4    # the screens, at 1760 x 3824 (and one at 8x)
for i in 0 1 2 3; do python3 tools/film.py render $i 4 & done; wait   # build/frames: 720 16-bit PNGs
python3 tools/sound.py               # build/audio
tools/master.sh                      # build/Oscuru-30-ProRes422HQ.mov and build/Oscuru-30.mp4
```

`python3 tools/film.py stills 0 156 300 ...` draws single frames into `build/stills` for checking.
A frame takes from a few seconds to a couple of minutes, depending on how much motion blur it
needs. The whole render takes about half an hour on four cores.

How the frames are made:

- **The lemon** (`tools/lemon.py`) is drawn from the icon's own geometry
  (`ios/App/Icon/AppIcon.svg`). The opening and its eight segments are parametrised by how far
  they are open; at the icon's opening they are the icon. Wide open, the opening is a lens
  (`lens`): a barrel stepping down in rings that shift against each other as the lens turns to
  face us, a coated front element, the reflection of a window toward the light and its inverted
  copy across the centre, and two small ghosts. Everything in the glass is placed from one angle,
  where the light is, so it all moves together as the light goes round the rind; where the light
  stops, the ghosts sit where the icon's own amber and teal glints are, and the glass hands over
  to the icon. The rind is dark except where the light is (`shade`, `sheen`).
- **The phone** is a plain black slab with no Dynamic Island and no buttons: it is not drawn as any
  particular device. Its corners are the continuous corners of the screens. It is placed in 3D and
  projected with a 45° lens. Its edge is a metal band with a line of light along it, lit warm from
  the left and cool from the right; a light behind it rims it against the dark; two soft
  reflections lie on the glass and brighten as it turns.
- **Depth of field.** In the close shots the lens is focused on what is being read, and the phone
  falls out of focus away from it. Depth on the phone's plane is linear, so the phone is drawn
  three times (sharp, soft and softer; the soft ones small, which is what keeps this fast) and the
  three are joined by gradients in the phone's own plane. It lets go while the phone moves fast,
  where motion blur covers it anyway.
- **Type.** The supers and the end card's words rise into place from behind a line, a word or a
  letter at a time (`rise_text`).
- **The screens** (`ui.html`, `ui.js`, `ui.css`) are the mock-up's, with the camera and the
  conversation driven frame by frame. Every word, symbol and position is the app's.
- **The photo** is IMG_2148 of the App Store screenshots (`ios/Tests/Showcase/library`). It is
  developed and edited by the app's own engine and script runtime, at its full size: `engine/` is
  a small macOS command, `promo-render`, that opens the photo with OscuruKit's `Engine` the way
  the app does and runs the assistant's two scripts (`edit/1-cinematic.js`, `edit/2-sky.js`) in
  its `ScriptRuntime`, through the same `photo` API the model uses. The Promo film edit workflow
  (`.github/workflows/promo-film.yml`) runs it on a macOS runner whenever `edit/` or `engine/`
  changes, and `tools/fetch-edit.sh` brings its renders into `photos/` (original, after each step,
  and `steps.json` with each step's settings). The edit leaves out halation: with this grade the
  engine's halation leaves a red-brown rim along the frame's edges, which it does not on the
  photo as opened.
- **The look** is applied in linear light: motion blur over a 180° shutter, bloom, a faint
  horizontal streak from the brightest things, a little halation, a trace of colour fringing
  toward the corners, a gentle vignette and grain. Motion blur takes as many samples as the motion
  needs: one for every 3.5 pixels the phone travels during the exposure, up to 48, so a fast move
  is a smear and never a row of copies.

## Before it airs

These are the things this build cannot settle itself:

- **App Store badge.** It is not drawn. The end card leaves room for it under the tagline, centred,
  at about y 840–975 of 1080. Place Apple's official "Download on the App Store" artwork there,
  per Apple's App Store marketing guidelines.
- **What is shown on the phone.** The screens are an HTML copy of the app, not a recording of it.
  The edit is the app's engine's render of the scripts in `edit/`, but those scripts, the
  assistant's notes and its answer were written for the film, not taken from a live session.
  Hence the super "Screen images simulated. Sequences shortened." For claim substantiation, record
  the live assistant editing this photo from this sentence, keep the recording, and put its own
  scripts in `edit/` and its own words in the film (`tools/timeline.py`, `ui.js`).
- **Legal super.** It is set in Inter Medium at 25 px of 1080, on two lines. Check its size and
  duration against the network's clearance standards, and enlarge it if they ask.
- **Touches.** The dots that show where the screen is touched are the film's, not the app's.
- **Fonts.** Inter is under the SIL Open Font License (`fonts/Inter-LICENSE.txt`). The phone's
  screens are set in SF Pro, as the app's are. Apple licenses SF Pro for mock-ups of apps' user
  interfaces, so confirm with counsel that this covers broadcast, or use a recording of the app's
  own screens.
- **Photo.** The Dolomites, Unsplash `photo-1508739773434-c26b3d09e071`, under the Unsplash License
  (commercial use allowed). Get a written release if the network asks for one.
- **Trademarks.** The phone is generic and no Apple product is named or drawn. Only the badge, once
  added, uses Apple's marks.
- **Music.** The score is a temp track, synthesised here and free of samples. Commission the final
  score on the cue sheet above.
- **Broadcast delivery.** The master is 23.976p. For a 29.97 interlaced air master, apply 2:3
  pulldown, which gives 900 frames. Titles sit inside title-safe (90%) and the action inside
  action-safe (93%). Add slate, bars and tone, and any captions, per the network's spec.
- **Measured.** The ProRes sound is -24.0 LKFS integrated, -6.4 dBTP true peak, with a 10.0 LU
  loudness range. Its decoded luma runs from 62 to 945 against the 10-bit legal range of 64–940.
  The overshoot is codec ringing at hard edges, and it is within EBU R103's tolerance. Run the
  network's own QC on the delivered file.
