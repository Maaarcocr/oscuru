# Oscuru performance and simplification review

Reviewed [build 78, commit 94add1e](https://github.com/Maaarcocr/oscuru/commit/94add1eeb54ddc34d1ef07e28a36496a73e95386) on 12 December 2026. Source links refer to that revision. This review covers the iPhone app from capture and import through editing, model requests and export.

The [final comparison results](https://github.com/Maaarcocr/oscuru/pull/19) precede removal of the speed test. References to its code and reproduction steps below apply to the historical builds.

## Changes since the review

The performance branch now reuses released textures after each completed tile and looks up compiled shaders before constructing their source. It stores two full-precision channels for guided filters where two suffice. The renderer requests only the tone fields an edit needs. The editor reuses the starting JPEG within a request, loads retained images as it writes model input, and defers offscreen style tiles.

In a local release build on software Vulkan, all nine renderer scenes and eight RAW outputs matched build 78 byte for byte. Peak graphics allocations for the 49 MP edited export fell from 1,622 to 1,261 MB. The 1024 px edited preview fell from 148 to 124 MB. These are renderer allocations, excluding other app memory. Phone latency still needs a repeat run.

A build 78 speed test aborted inside Core Image while drawing the comparison image. The report does not establish a cause. The comparison now waits for checked render tasks, frees its prepared source between cases and checks for interruptions. Repeat both sides on the same device because the Core Image drawing method has changed.

## Priorities at build 78

**First isolate the slowdown in edited pictures.** The new phone run shows 17–35% faster RAW noise reduction but slower results for every edited scene. Treat build 78 as a benchmark candidate. Keep build 77 available for a direct comparison. Two further experiments ran only on the development machine. One reduced peak graphics allocations for a 49 MP export by 369 MB with identical output. The other reduced local ProRAW noise reduction times by about 7%. Neither is in build 78.

| Priority | What to try | What would justify shipping it |
|---|---|---|
| 1 | [Separate the preview changes from RAW](#what-we-measured-on-the-iphone) | Repeatable gains on edited images with equivalent output and no loss of the NR improvements |
| 2 | [Recycle completed export textures](#4-recycle-completed-export-textures-earlier--medium-risk) | Lower peak memory across consecutive iPhone saves with no delay or pixel changes |
| 3 | [Look up RAW kernels by variant](#5-look-up-compiled-raw-kernels-before-formatting-shader-text--medium-risk) | Less CPU time preparing noise reduction on the phone |
| 4 | Reuse the imported photo’s RAW session and the request’s starting JPEG. Render only visible style tiles. | Fewer decodes, encodes and queued renders before the next visible picture |
| 5 | Measure the remaining GPU costs at each scale | A repeatable bottleneck in build 78 before changing the noise reduction algorithm |

## What we measured on the iPhone

The A20 Pro report supplied after the build 78 upload matches its 55 model-image and 53 style-tile passes. The report header omits the build number. The table treats this as build 78 and uses the [build 77 baseline](handoff-pr16.md#iphone-measurements). Times are median milliseconds from one benchmark per build. Negative changes mean less time. Core Image was measured alongside build 78. NR means both noise controls were set to 25.

| A20 Pro GPU, Metal | 77 | 78 | Change | Core Image |
|---|---:|---:|---:|---:|
| Bayer 13 MP open | 86 | 76.3 | −11.3% | 64.9 |
| Bayer white balance | 18.7 | 18.6 | −0.5% | 22.2 |
| Bayer preview, NR 25 | 104 | 76.2 | −26.7% | 22.7 |
| Bayer export | 18.9 | 20.9 | +10.6% | 42.6 |
| Bayer export, NR 25 | 317 | 263 | −17.0% | 47.9 |
| ProRAW 49 MP open | 652 | 769 | +17.9% | 728 |
| ProRAW white balance | 11.6 | 11.4 | −1.7% | 55.7 |
| ProRAW preview, NR 25 | 269 | 176 | −34.6% | Unsupported |
| ProRAW export | 14.9 | 16.7 | +12.1% | 63.8 |
| ProRAW export, NR 25 | 960 | 665 | −30.7% | Unsupported |
| Conversation card on open | 2.3 | 3 | +30.4% | 3.2 |
| Edited card, 1400 px | 23 | 25.8 | +12.2% | 10.4 |
| Edited full screen, 2048 px | 37.3 | 42.9 | +15.0% | 29.3 |
| Edited model image, 1024 px | 17.4 | 19 | +9.2% | 6 |
| Edited style tile, 360 px | 2.7 | 3.3 | +22.2% | 3.2 |
| Edited zoom at 100% | 46.1 | 68.5 | +48.6% | 130 |
| Edited export, 13 MP | 153 | 207 | +35.3% | 105 |
| Edited full screen of 49 MP | 39.3 | 54.2 | +37.9% | 36 |
| Edited export, 49 MP | 563 | 636 | +13.0% | 1220 |

- **RAW development.** All four NR cases improved. Core Image exposed both controls on the Bayer fixture, and Oscuru still took 3.35× as long for preview and 5.50× for export. The linear ProRAW fixture supported neither Apple setting. The reported 40.8 and 54.6 ms for Apple therefore exclude comparable reduction. With NR off, both warm white-balance and both tiled cases beat Apple. Both cold opens were slower than Apple.
- **Edited images.** Every edited scene took longer than in build 77. Zoom and the 49 MP export still beat Core Image. The 1024 px model image used 148 MB instead of 160 MB, yet took 19.0 ms instead of 17.4 ms. Fewer passes alone do not establish lower latency. The processor-only plan took 2.3 ms, up from 2.0 ms.
- **Attribution.** The two later Core Image controls for zoom and 49 MP export also rose, from 101 to 130 ms and from 871 to 1,220 ms. Run order, temperature and background load could contribute. The card’s control was roughly steady at 10.7 and 10.4 ms. A single run cannot isolate the cause. The full-screen profile shows the six float render passes rising from 15.5 to 19.7 ms. The two short single-channel blur directions fell from 12 dispatches to 10. Kernel profiles are separate runs and cannot be added to wall time.
- **Next comparison.** On the same phone, alternate build 77 and 78 with cooling between runs. Run the edited scenes first as well as after RAW. Record the thermal state, medians, slowest tenth, graphics allocations and image differences. If the slowdown repeats, isolate the [preview change](https://github.com/Maaarcocr/oscuru/commit/bd01ecc) from the [RAW change](https://github.com/Maaarcocr/oscuru/commit/8e4bb0a). Then separate resampling, short blur and wide blur changes one at a time. Preserve the faster NR path and test whether the preview changes earn their place.

The [RAW test](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/RawSpeed.swift#L8-L13) develops synthetic DNGs to GPU textures. The [renderer test](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/RenderBenchmark.swift#L145-L172) uses a pattern, simulated mask and prepared plan. A [real save](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/Engine.swift#L368-L408) also assembles a full canvas, encodes the JPEG and adds metadata. Adding the two benchmark rows would misstate save latency.

Local software Vulkan checks matched 17 build 77 output hashes. All seven [verification jobs](https://github.com/Maaarcocr/oscuru/actions/runs/48985416759) passed on this revision. The first UI run timed out during the preset scenario. The [English and Italian rerun](https://github.com/Maaarcocr/oscuru/actions/runs/48985416759/job/150676656002) passed on the same commit. It exercises a simulated external file open. The in-app picker still needs its own coverage. Use the phone measurements for performance decisions.

## First experiments

The first three findings come from source inspection. The fourth includes a local experiment. All four need device measurements.

### 1. Carry a single import into the editor · Medium risk

[Import](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/Library.swift#L125-L145) opens the saved original for a 480 px thumbnail. [The temporary session closes](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/Engine.swift#L311-L317), then [single-file navigation](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Views/LibraryView.swift#L341-L360) immediately [opens a new session](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/AppModel.swift#L110-L133). Each [RAW source](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/RawSource.swift#L53-L89) owns its prepared input. This can repeat decoding, preparation and GPU upload before the first useful card.

Let the existing open path claim that prepared session once, under the final library URL. Close it on failure, cancellation or abandonment. Keep bulk imports short-lived. Count decodes and uploads for a single Bayer and 49 MP ProRAW import, record time to first card and peak memory, and check framing and orientation. The 652 ms open result indicates the potential importance of cold work. It does not predict the savings.

### 2. Keep one “before” JPEG per instruction · Low risk

The [opening picture](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/PhotoEditor.swift#L400-L431) already shows the request’s starting state. [Each changed script](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/PhotoEditor.swift#L461-L474) renders that same state again, then renders its new result. [Encoding](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/Engine.swift#L328-L345) repeats even when the development is cached.

Reuse only the starting JPEG bytes for this instruction and rendering configuration. Rebuild on demand after a cold resume. Keep a distinct [transcript reference](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Transcript.swift#L307-L317) for each delivery because the [history policy](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Conversation.swift#L209) selects pictures by filename. Preserve both images after every change, all explicit `show()` results, labels and statistics. Replay three changed scripts, an unchanged one and Stop → Continue. Count encodes and compare the outgoing messages and pictures.

### 3. Render only visible style tiles · Low risk

The [style strip](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Views/Composer.swift#L326-L343) builds an eager stack. Each [versioned tile task](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Views/StyleTile.swift#L43-L46) can enqueue work on the [same serial queue](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Support/Rendering.swift#L15-L29) as the next card. One 360 px tile was already fast. Rendering dozens can still delay a visible edit.

Try `LazyHStack` with stable IDs. After awaiting the image, check cancellation before assigning it. Open 100 styles, scroll rapidly, apply a style and immediately dismiss. Count started renders, measure time to the next card, and verify old tasks cannot replace a newer image.

### 4. Recycle completed export textures earlier · Medium risk

The build 77 synthetic 49 MP edited export reported 101 texture allocations and 1,645 MB of graphics memory across 48 submissions. This is separate from the real save’s roughly 196 MB canvas at four bytes per pixel.

[Source uploads](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/RenderPass.swift#L443-L465) can request [fresh textures](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Transients.swift#L39-L47). They bypass the current frame’s free list because an upload can overwrite inputs still needed by recorded commands. [Released textures](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Transients.swift#L56-L84) can stay there across tiles. The [export loop](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Pictures.swift#L335-L356) already [waits per tile](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/GPU.swift#L500-L514).

**Local experiment, separate from build 78.** In a temporary copy of the release sources, call `frame.transients.finish()` after `deliver` returns in the synchronous tile loop. This returns **only released** textures to the existing pool after the GPU finishes each tile. Shared masks and other live state remain in the frame. The standard path waits until the whole frame finishes.

| Edited export | Texture pool budget | Standard peak | Per-tile recycling peak | Textures created |
|---|---:|---:|---:|---:|
| 13 MP | Default on this machine, 1,019 MB | 1,292 MB | 1,292 MB | 127 → 127 |
| 49 MP | Default on this machine, 1,019 MB | 1,622 MB | 1,254 MB | 175 → 148 |
| 13 MP | 512 MiB | 1,292 MB | 857–861 MB | 127 → 127 |
| 49 MP | 512 MiB | 1,622 MB | 888–889 MB | 175 → 148 |

These are peak [tracked texture and buffer bytes](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/GPU.swift#L207-L212) in decimal MB. The default 49 MP saving was 368,860,472 bytes, about 23%. The [pool size](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/TexturePool.swift#L40-L44) depends on the device. The smaller budget tests sensitivity to eviction. It could increase repeated allocations across pictures.

To reproduce, use the edited export scenes in `Benchmark.scenes()` with the pattern source, prepared subject mask and 1,024 px tiles. Run a release build on WSL with Mesa software Vulkan. Call `renderer.letGo()` and `gpu.resetMostMemory()` before each export. Use `gpu.profiled(kernels: false)` to count allocations. Run the prototype, baseline twice, then prototype again for each size and budget. SHA-256 of the concatenated tile bytes matched in every pair. Submissions held at 12 and 48 respectively. The experiment excludes JPEG encoding, the save canvas and total process memory.

**Decision on device.** Compare peak process footprint and elapsed time for one save and for several consecutive saves. Check border tiles, camera images, masks, frames and host uploads. Keep the existing protection for pending writes. Reject the change if pool eviction or churn outweighs the memory benefit.

## Reduce CPU work while recording RAW commands

### 5. Look up compiled RAW kernels before formatting shader text · Medium risk

The [RAW loader](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/RawKernels.swift#L13-L32) caches its source files, then repeatedly substitutes output formats. [GPU.kernel](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/GPU.swift#L294-L300) constructs a dictionary key containing the whole shader before it can return a cached pipeline. This happens in the [noise reduction loop](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/RawWork.swift#L712-L725) even when all pipelines are already compiled.

Use the [renderer’s existing approach](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Renderer.swift#L112-L118) for named RAW variants. Keep the lookup on the owning GPU. Include the library, shader name, entry point and both optional storage formats. Only expand the source on a miss. Keep full-source keys for arbitrary shader text. Test different devices, format pairs, concurrent requests and failures to compile. A global cache of device-specific pipelines could return the wrong pipeline.

**Isolated measurement.** A release-mode Swift probe in WSL warmed the luminance and colour edge and keep kernels. It timed only CPU lookup, with no GPU dispatch. Across eight runs per implementation in alternating order, 45 lookups of each of the four variants took a median 46.7 ms with the current path and 0.031 ms with a locked per-device dictionary keyed by variant. At 149 each, the medians were 154.8 and 0.101 ms. The counts come from the build 77 ProRAW profile. Foundation string costs differ across platforms. These figures cannot be applied directly to the iPhone.

**Full RAW development experiment.** In another local test, use that short key for all named RAW kernels, leaving the shader and settings unchanged. All eight RAW development hashes matched. The following medians cover six warm runs per configuration with noise reduction 25, alternating white balance, software Vulkan and no readback. The order was baseline, prototype, prototype, baseline with three timed runs per group. Preview uses half scale and export uses 2,048 px tiles.

| RAW workload | Build 78 code | Short keys | Time change |
|---|---:|---:|---:|
| 13 MP Bayer preview | 618 ms | 624.5 ms | 1.1% higher |
| 13 MP Bayer export | 1,532.5 ms | 1,436.5 ms | 6.3% lower |
| 49 MP ProRAW preview | 1,140.5 ms | 1,064.5 ms | 6.7% lower |
| 49 MP ProRAW export | 3,923.5 ms | 3,650 ms | 7.0% lower |

These are exploratory results with visible run-to-run variation. The Bayer preview showed no improvement. On the iPhone, time the code that prepares command lists separately from GPU waiting, then compare the four end-to-end medians. Keep this experiment separate from recycling export textures.

## GPU work after the phone rerun

### 6. Profile noise reduction at each scale · High risk

In the ProRAW export profile, the two edge kernels fell from 499 to 258 ms and the two keep kernels from 256 to 210.4 ms. Together they still account for 468.4 of 632 ms of profiled GPU work in build 78, about 74%. Each ran 149 times in both builds. These isolated times are unsuitable for predicting wall-clock gains.

Profile [edge and keep dispatches](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/RawWork.swift#L737-L801) by output size. Prototype horizontal row sums followed by vertical sums in [the 5 × 5 energy calculation](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/Kernels/noise_keep.wgsl#L24-L36). For a 16 × 16 output block, sample contributions drop from 6,400 to 2,880, at the cost of shared storage, another barrier and a different floating-point order. Naïvely fusing edge and keep could instead require 400 expensive edge outputs for 256 final pixels.

The Bayer preview calls for a different experiment. Its largest single kernel is now `raw.demosaic_sums` at 16.2 of 81.6 ms over 12 invocations, twice the count with NR off. Trace the regions needed by the two passes and the lifetime of those intermediates. Reuse is worthwhile only where the input, scale, borders and parameters match and the memory increase fits on the phone.

Compare each scale against the reference, especially mirrored borders, dark saturated colours, seams and the [very noisy preview rule](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Raw/RawDeveloper.swift#L142-L149). Reject visible regressions or tolerance failures. Keep the existing full-precision state.

### 7. Let a single decision drive adaptive tone work · Medium risk

[Program creation](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/RenderProgram.swift#L432-L447) already filters local edits. [Field preparation](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/RenderPass.swift#L587-L599) still builds a guided base unconditionally and independently decides which statistics to gather. Derive the requirements once from the retained edits. [Only highlights, shadows and clarity need the base](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Kernels/render.wgsl#L189-L218). Skip its four box passes for texture-only or dehaze-only edits. Check isolated and masked edits, including measurements that exclude locals.

The [heavy test edit](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/RenderBenchmark.swift#L67-L100) needs the base. For that case, profile a separate experiment using two channels for a self-guided filter. [Box terms](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Kernels/box_terms.wgsl#L22-L29) store the same value twice and its square twice when guide and input coincide. Keep the distinct-guide mask path unchanged. Compare bandwidth, pipeline count and timings at 1024, 1400 and 2048 px. Keep the simpler shader if the gain is marginal.

## Simplifications that can stand on their own

These are maintenance opportunities. No speedup is assumed.

| Remove duplication | Keep the behavior |
|---|---|
| Put the seven WGSL storage format names on [PixelFormat](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Resources.swift#L5) once, with Swift package visibility. Delete the duplicate switches in [Renderer](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruGPU/Renderer.swift#L309-L320) and [RawKernels](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/RawKernels.swift#L58-L70). | Check every format, including both formats used together by the RAW edge shaders. Compile all variants on Metal and Vulkan. |
| Extract one activity tracker for [regular renders](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/Engine.swift#L138-L157) and the [speed test](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/Engine.swift#L248-L267). Both maintain the same UUID, timestamps, state changes, failure flag and bounded history. | Keep session acquisition and large-work locking at their call sites. Check activity order and failure cleanup for background waits, concurrent renders and a thrown error. |
| Share the application of supported Core Image noise settings in [the fallback decoder](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/PhotoSession.swift#L238-L243) and [the benchmark](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruEngine/RawSpeed.swift#L316-L321). | Preserve each caller’s handling of as-shot white balance. Test a filter with each support flag independently and retain the support report. |

Keep the [stage-by-stage colour reference](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/FittedModel.swift#L798-L811) independent of the [optimized point model](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/FittedPoint.swift#L95-L114). Their similar vibrance calculations help catch mistakes in the production path.

## Smaller changes and scale tests

| Priority and risk | Change and expected benefit | How to decide |
|---|---|---|
| Next · Medium | [Camera capture](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/Camera.swift#L439-L503) writes a temporary DNG on the main actor. [Library import](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/Library.swift#L105-L145) copies it again. Pass captured data to the existing off-main folder creation path and write once. | Measure main-thread stalls and disk traffic for ProRAW and a burst. Preserve immutable originals, kept frames and failure recovery. |
| Next · Low | [Request construction](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Conversation.swift#L255-L275) collects JPEGs in a dictionary before [Base64 encoding](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Responses.swift#L15-L16). Load each retained reference when emitting its message to remove a pass and shorten raw byte lifetimes. | Compare peak memory and identical request content for a long thread, missing files, compaction and retries. Keep the [Worker’s streaming path](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/server/src/chat.ts#L49-L73) and charging unchanged. |
| Next · Medium | [Home](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Views/LibraryView.swift#L58-L74) scans the library for active editors. [Collection updates](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Views/LibraryCollection.swift#L110-L150) rebuild groups and snapshots even for transient state changes. Derive activity from open editors and rebuild sections only for structural changes. | Profile selection and progress updates with 5,000 photos. Verify visible metadata, ordering, timezone regrouping, deletion and selection. |
| Investigate · Medium | [Completed transcript tasks](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/App/Sources/Model/AppModel.swift#L157-L190) can keep [full conversations](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Transcript.swift#L219-L255) alive after editors close. Retain the pending open task only while opening, then share a weak actor reference while clients or writes still hold it. | Open and close 100 long threads, inspect retained actors and race reopen against queued writes. Guarantee one writer per photo, append-before-display and exact resume. |
| Investigate · High | The [unsupported opcode fallback](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruRaw/RawSource.swift#L100-L142) can invoke a [whole-frame CPU development](https://github.com/Maaarcocr/oscuru/blob/94add1eeb54ddc34d1ef07e28a36496a73e95386/ios/Packages/OscuruKit/Sources/OscuruCore/Raw/RawDeveloper.swift#L333-L370) per tile. Count calls before adding complexity. | Export a real affected DNG. If repeated, support the common opcode or use bounded per-export scratch storage. Avoid retaining an extra full 49 MP float RGB image. |

## After TestFlight

The [Reflex and QuickJS plan](reflex-plan.md) proposes one Swift implementation of the app’s workflows for native hosts and a developer CLI. Use the same user journeys to measure time to first useful picture, stale work and memory throughout the migration. Keep the paired hardware benchmarks independent. Baked linear DNG export is a separate follow-up.

## Acceptance criteria

Use the same phone, thermal conditions, photos and edit scripts for paired runs. Repeat Diagnostics three times per build and keep median and slowest-tenth times. Separately trace single import → first card, instruction → visible result and Save → completion, with peak process memory. Use local Instruments measurements only. Retain a change when its benefit repeats beyond run-to-run variation and output passes the [pipeline contract](pipeline.md). Run the affected Core, GPU, Engine, Scripting and UI tests, especially tiled versus whole-frame output and transcript replay.
