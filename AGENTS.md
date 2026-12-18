# AGENTS.md

## Project summary

Oscuru is a native iPhone RAW photo editor (Swift, SwiftUI, its own renderer on WebGPU, QuickJS-ng; iOS 27+). There are no manual editing controls: the person describes what they want and a remote model edits the photo by writing JavaScript for one tool, `execute_edit_script`. The phone runs the scripts and renders with its own engine. The model is reached through Oscuru's own small server (`server/`: a Cloudflare Worker in front of Cloudflare's AI Gateway), which chooses it, and is paid for with credits the person buys in the app and keeps with their Apple ID.

Status: first prototype (0.1).

## Source-of-truth documents

- `docs/architecture.md`: how it is built and why.
- `docs/photo-api.d.ts`: the scripting API, generated from `OscuruCore/PhotoAPI.swift` (`UPDATE_API_DOCS=1 swift test`).
- `server/README.md`: the server: who someone is (their Apple ID, through the app transaction StoreKit gives the app), credits, the model it chooses and what goes through to it, setting it up.
- `docs/expo.md`: building and publishing with Expo's build service.
- `docs/releasing.md`: shipping, for agents: deploying the server and oscuru.com, TestFlight and App Review, another app on the App Store, and the secrets on GitHub.
- `AGENTS.md` (this file): how to work here.

## Product rules (from the owner)

- **Simple and AI-driven.** The editor is the photo and a prompt. Do not add sliders, curve editors or other manual controls; this is not Lightroom.
- **Few screens, nothing twice.** Home is styles, photos and the camera; photos chosen there are shared, saved or deleted, and a photo pressed offers the same in the system's menu. A photo is its conversation, a composer with Styles beside it, and Save and Share. A feature gets one place, where it is used, in plain sight; no menus of extras, no second entry point for the same thing.
- **The assistant's prompt says the job, and stays short.** `Prompt.system` says who the assistant is, what it works with and may not do, how its tool answers, and that the person's words say how far to go, from a precise correction to an editorial take of its own. It reads that from what they wrote: there is no control for it. How to use the API is said once, in the API's own documentation (`PhotoAPI.swift`). It also says, in one paragraph, what to look for in its own work (halos, grit, colour louder than the light, needless clipping, skin off its hue, mask edges): signs to see, not limits on settings. Craft for kinds of picture (skin, landscapes, night, film looks…) and worked examples live in `photo.guide(topic)` (`Guide.swift`), read when the model asks, never in the prompt. Do not add to the prompt: no recipes, no worked examples, no caution ("be restrained", ceilings on settings). When the assistant edits badly, rewrite the prompt simpler; a simple prompt goes further than a complex one.
- **The camera shoots RAW, two ways, and the person chooses.** Zero processing (the default) is Bayer RAW and nothing else, each lens at its own zoom: one frame, unless the person has turned on Frames in Settings and raised it in the camera. Then that many RAW frames are taken (at one exposure or bracketed in exposure, back to back or spaced, as the person set beside the frames dial), merged into one RAW file the camera's own way (`FrameSet.make`: lined up and averaged around the sharpest, movement frozen) with nothing more done to it (no smoothing within a frame, no sharpening, no tone), and kept beside it. How kept frames are merged after that is a photo setting the assistant changes in the conversation (`EditingState.frames`: which frames, how they are lined up, how each place is made from them, onto what grid), never a control on a screen. Keep it a few independent choices that combine, not a list of effects. ProRAW is Apple's processed RAW at the sensor's full size, and only there does the viewfinder zoom between lenses: the shot is the lens's whole frame and the zoom is the crop the photo starts with (`PhotoDefaults.framing`). Do not add processed (JPEG/HEIC) capture, merging decided anywhere else, or looks applied at capture; development happens in the conversation.
- **The exposure is the photographer's.** Aperture (where the lens has one), time, ISO and focus are each the camera's until set by hand on its dial, in any mix, and what is set is what is shot: never let the capture use a time or an ISO of its own for a shot whose values were set. The line of values, the histogram and the stripes on blown highlights are always on screen. The camera is the one place with manual controls; editing stays a conversation.
- **No limits on the assistant.** No cap on scripts per request, no spending limits, no request timeouts, no token caps (an answer may be as long as the model allows). Record what it costs; never stop it for cost or time. Only the person stops it, or their credits running out: the server then refuses the next request, and Continue picks the work up once they buy more.
- **Credits belong to the Apple ID.** No sign-up, accounts or passwords: the server knows a person by the Apple-signed app transaction StoreKit gives the app, the same on every device. The server keeps purchases and what each Apple ID spent, and nothing else; the app is the source of truth for everything else.
- **The assistant sees its work.** After every script that changes the photo it gets the picture before and after; scripts can ask for more with `photo.show()`. Keep that.
- **The scripting environment is a REPL.** One QuickJS-ng context per open photo, kept between scripts. Stop interrupts the running script and clears that context.
- **No AI image generation.** The assistant never generates, paints or replaces image content with a generative model, and nothing adds what the camera did not record. Any programmatic image processing is fine: development, film grain, halation, masks and local adjustments, on-device image analysis to find a subject or people. Scripts set parameters; the engine renders them.
- **One tool.** New abilities are new members of the `photo` API (documented in `PhotoAPI.swift`), not new tools.

## Engineering rules

- **Screens are models; views draw them.** Every screen's state and actions live in `OscuruFlow` (platform-free), and its SwiftUI view reads the model and sends its actions, deciding nothing. What only a platform can do is a protocol in `Services`, given at launch; a system screen (picker, share sheet) is asked for through `PlatformRequests`. A new flow gets a journey in `OscuruFlowTests` before its view.
- **One way to do each thing.** One editing path (`PhotoEditor.set`), one history (the transcript), one way to get pictures of a photo (`PhotoRenderer`), one way to turn a style into settings (`Style.applied`), one way out of the app (`AppModel.export`, which saving to Photos builds on), and on screen one Save button, one Share button, one style tile and one naming alert. Before adding a second way to do something, change the first.
- **The transcript is the conversation.** A photo's thread and what the model is told are read from its append-only `Transcript`; nothing is kept beside it, and every step is written before it is shown. The loop starts from whatever the transcript says, so it can always pick up where it stopped (see `docs/architecture.md`, Agent).
- **Scripts reach only `photo` and `console`.** All of the API goes through the single native bridge in `ScriptRuntime`.
- **The original file is never written.** Neither are a shot's kept frames; a merge of them is a file of its own.
- **The server chooses the model.** The person never picks one and the app never names one: the server puts the model in front of every request (`MODEL` in `server/cloudflare.config.ts`, an alias on Cloudflare's AI Gateway whose model is changed in its dashboard) and passes the rest on without opening it. One format for every provider, OpenAI's Responses format (`Responses.swift`), and nothing translates to or from it: the transcript keeps what the model returned as it came, `Conversation.input` writes each request in it, and `ChatStream` reads answers in it. `Agent.swift` knows nothing about rendering. No prices are kept anywhere: the server charges each request what Cloudflare's AI Gateway logs it as costing.
- **English and Italian.** Every user-facing string is a key in `Localizable.xcstrings`, in both languages, used through the symbol Xcode generates for it (`Text(.libraryToday)`, `.librarySelected(count)`); counts are the catalog's plural forms, never a branch in code. `L10n.swift` only puts catalog words together (a step's title, an amount of credits). `scripts/check-strings.py` fails on a missing, unused or untranslated key.
- **Privacy.** No analytics, crash reporting or third-party SDKs.
- Stock SwiftUI and UIKit, plain code, few moving parts: before building something, use what the SDK already does (Home is the system's collection view, so choosing photos, finger runs and menus are UIKit's own). A screen that fights the system's components is reshaped to fit them, not the other way round.

## Commands

```sh
./scripts/fetch-models.sh                               # the on-device depth model (about 25 MB, not in git); builds call it
./scripts/fetch-webgpu.sh                               # pinned wgpu-native, LibRaw and QuickJS-ng sources for the package
swift test --package-path ios/Packages/OscuruKit        # core, scripting, GPU and the app's journeys on Linux and macOS, plus the Apple engine on macOS
swift run --package-path ios/Packages/OscuruKit oscuru-cli ls   # the app without its screens, on fixtures (docs/architecture.md)
UPDATE_API_DOCS=1 swift test --package-path ios/Packages/OscuruKit   # after changing the photo API
python3 scripts/check-strings.py
(cd ios && xcodegen generate)
./scripts/test-ios.sh                                    # macOS: app UI tests (CI: English only; UI_TEST_RUNS=en:US:light)
./scripts/app-store-screenshots.sh                      # macOS: the App Store's captures; node scripts/app-store/compose.js captions them
(cd server && npm ci && npm run check && npm test)      # the server (Node 22.18+); end-to-end run in server/README.md
```

## Testing expectations

- Change the server (credits, metering, what goes through): `server/test`, and the end-to-end run (`server/test/e2e.mjs`) for anything a request or a purchase touches.

- Change the editing state, the colour pipeline, styles, the transcript or the agent loop: `OscuruCoreTests`.
- Change the renderer or what a stage does: `OscuruGPUTests`, against the reference renderer (`docs/pipeline.md` is the contract between the stages).
- Change the engine (opening photos, sizes, colour spaces, directions, masks, exports, RAW decoding): `OscuruEngineTests`.
- Change the scripting environment or the photo API: `OscuruScriptingTests`.
- New user-facing flows, or a change to what a screen does: a journey in `OscuruFlowTests` (Linux, fast), and extend `OscuruUITests` (it runs against a sample photo and a played-back model, `-ui-testing`), finding elements by accessibility identifier.
- A change to a screen the App Store shows: run the App Store screenshots workflow (`AppStoreScreenshots`, on the photos in `ios/Tests/Showcase`; words in `scripts/app-store/captions.json`), and see `docs/app-store.md`.

## Git

- Never commit signing material, API keys or tokens (the server's Cloudflare token is a Worker secret, and the providers' keys live in AI Gateway), or the generated `ios/Oscuru.xcodeproj`.
