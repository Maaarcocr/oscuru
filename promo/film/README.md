# Oscuru :30

A thirty-second spot for Oscuru: an iris opening on a point of light, the iris becoming the lemon of
the app's icon, the lemon opening onto the camera, a shot, and the conversation that develops it.
Everything is made here from code: the frames with Skia and numpy, the phone's screens by the
browser from the HTML mock-up (`../mockup`), and the sound synthesised. The edit shown is the app's own.

| | |
| --- | --- |
| Length | 30.03 s: 720 frames at 23.976 fps (24000/1001) |
| Picture | 1920 x 1080, progressive, BT.709, drawn at 3840 x 2160 and brought down |
| Sound | 48 kHz, 24-bit stereo, -24 LKFS integrated, true peaks under -2 dBTP (ATSC A/85) |
| Masters | `build/Oscuru-30-ProRes422HQ.mov` (ProRes 422 HQ, 10-bit 4:2:2, PCM) for broadcast; `build/Oscuru-30.mp4` (H.264 High, AAC 320k) for the web; `build/Oscuru-30-review.mp4` (H.264, about 15 Mbit/s) to pass around |

## The film

**Idea.** Every photograph starts as an aperture opening. Oscuru's starts as a lemon. The film
opens like a title sequence, with a single point of light and a metal iris, and the iris becomes
the icon. Through it we find the world, which turns out to be the camera's viewfinder. One press,
one sentence, and the photo is developed. Two supers carry the whole message, and they join on the
end card: **Shoot RAW.** **Say the rest.**

| # | Shot | Frames | Seconds | What happens |
| --- | --- | --- | --- | --- |
| 1 | Glint | 0–42 | 0.0–1.8 | Black. A point of light travels across the dark and stops dead centre, with a lens flare streak. |
| 2 | Aperture | 42–120 | 1.8–5.0 | Around it an eight-bladed iris in machined black metal opens a stop at each of five detents (44, 56, 68, 80, 92). Light pours through, then dims to the dark of the glass. The barrel is engraved OSCURU · ZERO PROCESSING · RAW · ƒ1.8. |
| 3 | Lemon | 120–186 | 5.0–7.8 | The metal turns into the lemon of the icon, blade by blade, swept round like a dial (118–154), and the leaf unfurls (146–172). At 156 the lemon is complete, and its four-note motif rings. |
| 4 | Through | 186–240 | 7.8–10.0 | The aperture opens all the way onto the mountains, and we fly through it. |
| 5 | Camera | 240–330 | 10.0–13.8 | Pull back: the mountains are the viewfinder of the camera, on a phone held sideways. The histogram, ƒ1.8 · 1/1250 · ISO 80 and the lenses are all live. **Shoot RAW.** The shutter falls on a beat (298), the viewfinder blinks (299), and the shot lands beside the shutter (310). |
| 6 | Turn | 330–378 | 13.8–15.8 | The phone turns upright, and the shot opens into its conversation. |
| 7 | Ask | 378–468 | 15.8–19.5 | The field is tapped. "Make it cinematic and bring back the sky" is typed and sent. **Say the rest.** |
| 8 | Work | 468–564 | 19.5–23.5 | The assistant looks, takes two steps ("Starting with a restrained cinematic grade." "The sky is back. Calming the blues a little and checking the light…"), and answers. The photo on the card is developed with each step. |
| 9 | Reveal | 564–636 | 23.5–26.5 | We push into the photo until it fills the frame. A wipe sweeps across it, BEFORE then AFTER. |
| 10 | End card | 636–720 | 26.5–30.0 | The iris closes into the lemon. **Oscuru**, then *Shoot RAW. Say the rest.*, with space reserved beneath for the App Store badge. |

The legal super "Screen images simulated. Sequences shortened." is on screen from 240 to 568,
from the camera's first frame until the push into the photo begins. It fades out then because the
phone sweeps across its place.

All of the timing lives in `tools/timeline.py`. The compositor, the sound and the screen recording
all read it from there, so a cue moved there moves everywhere.

### Cue sheet

The score is a temp track. It is the brief for a composer: their score replaces it on these cues.
The film's tempo is **119.88 BPM**, a beat every 12 frames, with the first downbeat at frame 239,
where the world arrives. Key of D.

| Frame | Time | Cue |
| --- | --- | --- |
| 0 | 0:00.00 | Low drone, D and A. |
| 4–34 | 0:00.17 | The glint: rising air and a glassy tone. |
| 44, 56, 68, 80, 92 | 0:01.84 | Aperture detents (mechanical clicks); a pad swells with the light. |
| 118–154 | 0:04.92 | Shimmer sweeping round with the morph. |
| 156 | 0:06.51 | **Sonic logo**: D5 A5 F#5, then D6, plucked. |
| 188–240 | 0:07.84 | A rush builds through the aperture. |
| 239 | 0:09.97 | Bar 1 (D): sub drop and the low hit as the world arrives. Half-time kick, bass, wind. |
| 287 | 0:11.97 | Bar 2 (Bm). |
| 298–299 | 0:12.43 | **Shutter**, on the beat. |
| 310 | 0:12.93 | Chime as the shot lands. |
| 335 | 0:13.97 | Bar 3 (G): the kick holds back for the turn; whooshes for the turn and the zoom. |
| 383 | 0:15.97 | Bar 4 (A): the arpeggio starts. |
| 404–448 | 0:16.85 | Key taps, one on each typed letter. |
| 431 | 0:17.98 | Bar 5 (D): four on the floor, hats. |
| 452 | 0:18.85 | Send whoosh. |
| 461–552 | 0:19.23 | Working ticks; a chime at each step (492, 522) and when it's done (552). |
| 479, 527 | 0:19.98 | Bars 6 (Bm) and 7 (G). |
| 566 | 0:23.61 | Into the photo: the drums drop out and a whoosh carries us in. |
| 575 | 0:23.98 | Bar 8 (A): the score breathes in, the A chord swelling under a rising cymbal. |
| 599 | 0:24.98 | **The wipe lands on D**, on the beat: kick, crash, bass, the full chord and a sub hit. The arpeggio carries on through the before and after. |
| 636–664 | 0:26.53 | The iris closes on G: the detents again, faster. |
| 664 | 0:27.69 | **Sonic logo** again, fuller, over the full D chord held to the end, with a sub drop. |
| 704–720 | 0:29.36 | Fade to silence. |

The stems are `build/audio/music.wav` and `build/audio/effects.wav`, and their mix is
`build/audio/mix.wav`. `master.sh` turns the mix into `build/audio/master.wav`.

## Making it

Needs Python 3 (numpy, opencv-python, Pillow, skia-python), Node with Playwright and its Chromium,
and ffmpeg. It was made with skia-python 144.1, numpy 2.5, OpenCV 5.1, Pillow 13, Node 22 and
ffmpeg 6.1.

```sh
cd promo/film
./fetch-fonts.sh                     # Inter, for the supers and the end card (not in git)
../mockup/fetch-fonts.sh             # SF Pro, for the phone's screens (not in git)
python3 tools/photos.py              # the photo as the app edited it, at full size: build/photos
python3 tools/timeline.py            # the screen's states: build/ui-states.json
node tools/ui.cjs build/ui-states.json build/ui 4    # the screens, at 1760 x 3824 (and one at 8x)
for i in 0 1 2 3; do python3 tools/film.py render $i 4 & done; wait   # build/frames: 720 16-bit PNGs
python3 tools/sound.py               # build/audio
tools/master.sh                      # build/Oscuru-30-ProRes422HQ.mov and build/Oscuru-30.mp4
```

`python3 tools/film.py stills 0 156 300 ...` draws single frames into `build/stills` for checking.
A frame takes 5 to 40 seconds, depending on how much motion blur it needs. The whole render takes
about half an hour on four cores.

How the frames are made:

- **The iris and the lemon** (`tools/lemon.py`) are drawn from the icon's own geometry
  (`ios/App/Icon/AppIcon.svg`). The opening and its eight segments are parametrised by how far
  they are open; at the icon's opening they are the icon. The metal iris uses the same geometry in
  steel, and the morph sweeps from one to the other.
- **The phone** is a plain black slab with no Dynamic Island and no buttons: it is not drawn as any
  particular device. Its corners are the continuous corners of the screens. It is placed in 3D and
  projected with a 45° lens.
- **The screens** (`ui.html`, `ui.js`, `ui.css`) are the mock-up's, with the camera and the
  conversation driven frame by frame. Every word, symbol and position is the app's.
- **The photo** is IMG_2148 of the App Store screenshots. Its original and the cinematic edit are
  the app's own renders (the screenshots in `../mockup/assets`), carried onto the full-size photo
  by `tools/photos.py`. The edit is colour and tone, so it carries; the detail is the photo's own.
- **The look** is applied in linear light: motion blur over a 180° shutter, bloom, a little
  halation, a gentle vignette and grain.

## Before it airs

These are the things this build cannot settle itself:

- **App Store badge.** It is not drawn. The end card leaves room for it under the tagline, centred,
  at about y 840–975 of 1080. Place Apple's official "Download on the App Store" artwork there,
  per Apple's App Store marketing guidelines.
- **What is shown on the phone.** The screens are an HTML copy of the app, not a recording of it.
  The edit is the app's real render, but the words in the conversation are those of the UI tests'
  played-back model (`ios/App/Sources/Support/UITesting.swift`), not a live answer. Hence the super
  "Screen images simulated. Sequences shortened." For claim substantiation, keep a screen
  recording of the live assistant making this edit on this photo from this sentence. Or record that
  session and use its words.
- **Legal super.** It is set in Inter Medium at 26 px of 1080. Check its size and duration against
  the network's clearance standards, and enlarge it if they ask.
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
- **Measured.** The ProRes sound is -24.0 LKFS integrated, -3.9 dBTP true peak, with a 10.4 LU
  loudness range. Its decoded luma runs from 62 to 945 against the 10-bit legal range of 64–940.
  The overshoot is codec ringing at hard edges, and it is within EBU R103's tolerance. Run the
  network's own QC on the delivered file.
