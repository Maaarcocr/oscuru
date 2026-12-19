package com.oscuru.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.DngCreator
import android.hardware.camera2.TotalCaptureResult
import android.graphics.ImageFormat
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.util.Size
import android.view.OrientationEventListener
import android.view.Surface
import androidx.camera.camera2.interop.applyCamera2InteropAsync
import androidx.camera.camera2.interop.camera2Interop
import androidx.camera.camera2.interop.toCameraSelector
import androidx.camera.core.Camera
import androidx.camera.core.ExperimentalGetImage
import androidx.camera.core.FocusMeteringAction
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageCapture
import androidx.camera.core.ImageCaptureException
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.SessionConfig
import androidx.camera.core.UseCase
import androidx.camera.core.resolutionselector.AspectRatioStrategy
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

/**
 * The phone's camera, through CameraX, for the shared Swift's `Camera` (OscuruAndroid/AndroidCamera.swift):
 * Swift decides what the person set and when to shoot; this runs the camera and hands back what it
 * did. CameraX runs the camera (sessions, the viewfinder in a PreviewView, focus and metering, the
 * phone's rotation); what it doesn't do (a time, an ISO or a focus set by hand) goes to the camera
 * through its Camera2 interop. Shots are the sensor's RAW frames with nothing done to them, written
 * as DNG by Android's own DngCreator with the lens's own characteristics and shading map.
 *
 * Lenses: each back camera that gives RAW. A logical camera (one made of several, as on Pixels)
 * stands for its own main lens, and each of its other lenses that gives RAW is offered by itself,
 * its frames asked of that lens alone.
 *
 * Calls (`"call": "camera"`), each answered on the main thread (CameraX's own):
 * `access`, `configure`, `observe` (stays open: readings and live frames for the instruments),
 * `start`, `stop`, `use`, `focusAt`, `focus`, `bias`, `apply`, `capture`, `burst`.
 */
@SuppressLint("UnsafeOptInUsageError")
object RawCamera {
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())
    private val onMain = Executor { main.post(it) }
    /** The instruments' frames are measured on a thread of their own, so the camera never waits for them. */
    private val meterThread = Executors.newSingleThreadExecutor { Thread(it, "Oscuru camera meter") }
    /** The camera's readings of each frame, and the shots' DNGs, written away from the main thread. */
    private val workThread = Executors.newSingleThreadExecutor { Thread(it, "Oscuru camera") }
    private val manager by lazy { context.getSystemService(CameraManager::class.java) }

    /** Asks for camera access over the activity; answers with whether it was given. Set by MainActivity. */
    var ask: ((Boolean) -> Unit) -> Unit = { it(false) }

    class Lens(
        val id: String, val camera: String, val physical: String?, val zoom: Double,
        val characteristics: CameraCharacteristics,
    ) {
        // Long lenses by whole numbers, as phones name them (the Pixel's telephoto is 4.6×: "5").
        val label: String get() = (if (zoom < 0.8) 0.5 else if (zoom >= 3) zoom.roundToInt().toDouble() else (zoom * 2).roundToInt() / 2.0).let { if (it == it.toInt().toDouble()) "${it.toInt()}" else "$it" }
        val rawSize: Size get() = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
            .getOutputSizes(ImageFormat.RAW_SENSOR).maxBy { it.width.toLong() * it.height }
        val nearest: Float get() = characteristics.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f
        val times: ClosedFloatingPointRange<Double> get() =
            characteristics.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)?.let { it.lower / 1e9..it.upper / 1e9 } ?: (1.0 / 8000)..1.0
        val isos: ClosedFloatingPointRange<Double> get() =
            characteristics.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)?.let { it.lower.toDouble()..it.upper.toDouble() } ?: 50.0..3200.0
        /** The shortest time a frame can take with the RAW stream running (a time set shorter still takes this long). */
        val shortestFrame: Long get() = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
            .getOutputMinFrameDuration(ImageFormat.RAW_SENSOR, rawSize)
        val apertures: FloatArray get() = characteristics.get(CameraCharacteristics.LENS_INFO_AVAILABLE_APERTURES) ?: floatArrayOf(1.8f)
        val orientation: Int get() = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
    }

    private var lenses = listOf<Lens>()
    private var lens: Lens? = null
    private var provider: ProcessCameraProvider? = null
    private var camera: Camera? = null
    private var still: ImageCapture? = null
    private var running = false
    /** What the bound camera was made for. */
    private var bound: Pair<Lens, PreviewView>? = null

    /** The viewfinder on screen (CameraScreen's), or none. From the main thread. */
    var viewfinder: PreviewView? = null
        set(value) {
            field = value
            if (value == null) unbind() else bind()
        }

    // What the person set: nil is the camera's.
    private var time: Long? = null
    private var iso: Int? = null
    private var bias = 0.0
    /** A focus set by hand, as a lens position (0 nearest, 1 farthest). */
    private var focus: Double? = null
    /** What the camera is doing now, from the latest frame. */
    @Volatile private var last: CaptureResult? = null
    @Volatile private var observer: Int? = null
    private var lastReading = 0L
    private var lastStatistics = 0L
    private var orientations: OrientationEventListener? = null

    private fun reply(id: Int, json: JSONObject, body: ByteArray? = null) = Oscuru.reply(id, json.toString().toByteArray(), body)
    private fun last(id: Int, json: JSONObject = JSONObject(), body: ByteArray? = null) = reply(id, json.put("last", true), body)
    private fun fail(id: Int, message: String) = reply(id, JSONObject().put("error", message))

    /** A call from Swift, from any thread. */
    fun call(id: Int, json: JSONObject, body: ByteArray?) = main.post {
        try {
            when (json.optString("step")) {
                "access" -> access(id)
                "configure" -> configure(id)
                "observe" -> {
                    // A camera opened again: the last one's readings end.
                    observer?.let { last(it) }
                    observer = id
                }
                "start" -> {
                    running = true
                    watchOrientation(true)
                    bind()
                    last(id)
                }
                "stop" -> {
                    running = false
                    watchOrientation(false)
                    unbind()
                    last(id)
                }
                "use" -> use(id, json.getString("lens"))
                "focusAt" -> {
                    focusAt(json.getDouble("x"), json.getDouble("y"))
                    last(id)
                }
                "focus" -> {
                    focus = if (json.isNull("position")) null else json.getDouble("position")
                    options()
                    last(id)
                }
                "bias" -> {
                    bias = json.getDouble("bias")
                    applyBias()
                    last(id)
                }
                "apply" -> apply(id, json)
                "capture" -> capture(id)
                "burst" -> burst(id, json.getInt("count"), json.optDouble("bracket", 0.0), json.optDouble("interval", 0.0))
                else -> fail(id, "the camera has no step ${json.optString("step")}")
            }
        } catch (e: Exception) {
            Log.w("Oscuru", "Camera: ${json.optString("step")} failed", e)
            fail(id, e.message ?: e.toString())
        }
    }

    fun start(context: Context) {
        this.context = context.applicationContext
    }

    // MARK: Access and lenses

    private fun access(id: Int) {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            return last(id, JSONObject().put("allowed", true))
        }
        ask { allowed -> main.post { last(id, JSONObject().put("allowed", allowed)) } }
    }

    /** Whether a camera gives RAW frames: says it can and lists a size for them (the Pixel's 9× says it can and lists none: a crop, not a lens). */
    private fun gives(characteristics: CameraCharacteristics) =
        characteristics.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)?.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_RAW) == true &&
            rawSizes(characteristics).isNotEmpty()

    private fun rawSizes(characteristics: CameraCharacteristics): List<Size> =
        characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)?.getOutputSizes(ImageFormat.RAW_SENSOR)?.toList() ?: emptyList()

    /** What the camera says of itself, for the log. */
    private fun described(id: String, characteristics: CameraCharacteristics): String {
        val focal = characteristics.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.joinToString("/") ?: "?"
        val sensor = characteristics.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)
        val pixels = characteristics.get(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE)
        val active = characteristics.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)
        val raw = characteristics.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)?.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_RAW) == true
        return "$id: ${focal} mm, sensor ${sensor?.width}×${sensor?.height} mm, pixels $pixels, active ${active?.width()}×${active?.height()}, " +
            "${"%.0f".format(java.util.Locale.ROOT, fullFrame(characteristics))} mm full frame, RAW ${if (raw) "yes" else "no"} sizes ${rawSizes(characteristics)}"
    }

    /** The lens's focal length as on a full-frame camera, in millimetres. */
    private fun fullFrame(characteristics: CameraCharacteristics): Double {
        val focal = characteristics.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull() ?: return 0.0
        val size = characteristics.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE) ?: return 0.0
        return focal * hypot(36.0, 24.0) / hypot(size.width.toDouble(), size.height.toDouble())
    }

    private fun findLenses(): List<Lens> {
        val found = mutableListOf<Pair<String, String?>>()
        var main: CameraCharacteristics? = null
        for (camera in manager.cameraIdList) {
            val characteristics = manager.getCameraCharacteristics(camera)
            if (characteristics.get(CameraCharacteristics.LENS_FACING) != CameraMetadata.LENS_FACING_BACK) continue
            Log.i("Oscuru", "Camera: ${described(camera, characteristics)}")
            if (!gives(characteristics)) continue
            if (main == null) main = characteristics
            found += camera to null
            val logical = characteristics.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
                ?.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA) == true
            if (!logical) continue
            // Its other lenses, each by itself: not the one the logical camera already is at 1×.
            val own = fullFrame(characteristics)
            for (physical in characteristics.physicalCameraIds) {
                val each = manager.getCameraCharacteristics(physical)
                Log.i("Oscuru", "Camera:   ${described("$camera:$physical", each)}")
                if (!gives(each) || abs(fullFrame(each) / own - 1) < 0.08) continue
                found += camera to physical
            }
        }
        val reference = main?.let { fullFrame(it) }?.takeIf { it > 0 } ?: return emptyList()
        // The Pixel also lists crops of its lenses as cameras of their own (its 2× and 9×: the same lens
        // over the middle of the sensor). Only the lenses are offered: for each focal length, the
        // camera with the whole sensor.
        fun sensorArea(c: CameraCharacteristics) = c.get(CameraCharacteristics.SENSOR_INFO_PHYSICAL_SIZE)?.let { it.width * it.height } ?: 0f
        fun focal(c: CameraCharacteristics) = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.firstOrNull() ?: 0f
        val whole = found.groupBy { (camera, physical) -> "$camera/${focal(manager.getCameraCharacteristics(physical ?: camera))}" }
            .values.map { same -> same.maxBy { (camera, physical) -> sensorArea(manager.getCameraCharacteristics(physical ?: camera)) } }
        // CameraX can't take a lens's own RAW frames (it sizes them by the logical camera's, and zoom
        // stays on the main sensor while RAW runs): for now, only the camera itself.
        return whole.filter { (_, physical) -> physical == null }.map { (camera, physical) ->
            val characteristics = manager.getCameraCharacteristics(physical ?: camera)
            val zoom = fullFrame(characteristics) / reference
            Lens(if (physical == null) camera else "$camera:$physical", camera, physical, if (abs(zoom - 1) < 0.05) 1.0 else zoom, characteristics)
        }.distinctBy { it.label }.sortedBy { it.zoom }
    }

    private fun configure(id: Int) {
        lenses = findLenses()
        lens = lenses.firstOrNull { it.zoom == 1.0 } ?: lenses.firstOrNull()
        val json = JSONObject()
            .put("lenses", JSONArray(lenses.map { JSONObject().put("id", it.id).put("label", it.label).put("zoom", it.zoom) }))
            .put("rotation", lens?.orientation ?: 90)
        lens?.let { json.put("lens", it.id).put("limits", limits(it)) }
        Log.i("Oscuru", "Camera: lenses ${lenses.joinToString { "${it.id} ${it.label}× ${it.rawSize}" }}")
        val future = ProcessCameraProvider.getInstance(context)
        future.addListener({
            provider = future.get()
            bind()
            last(id, json)
        }, onMain)
    }

    private fun limits(lens: Lens) = JSONObject()
        .put("apertures", JSONArray(lens.apertures.map { it.toDouble() }))
        .put("times", JSONArray(listOf(lens.times.start, lens.times.endInclusive)))
        .put("isos", JSONArray(listOf(lens.isos.start, lens.isos.endInclusive)))
        .put("focus", lens.nearest > 0)

    private fun use(id: Int, lensID: String) {
        val next = lenses.firstOrNull { it.id == lensID } ?: return fail(id, "no lens $lensID")
        lens = next
        // What was set stays set, as far as this lens goes; focus goes back to the camera.
        time = time?.let { it.coerceIn((next.times.start * 1e9).toLong(), (next.times.endInclusive * 1e9).toLong()) }
        iso = iso?.let { it.coerceIn(next.isos.start.toInt(), next.isos.endInclusive.toInt()) }
        focus = null
        bind()
        last(id, JSONObject().put("limits", limits(next)).put("exposure", exposure()))
    }

    private fun exposure() = JSONObject().apply {
        time?.let { put("time", it / 1e9) }
        iso?.let { put("iso", it) }
    }

    // MARK: The camera

    /** How the phone is held, for the shots: CameraX turns their orientation by it. */
    private fun watchOrientation(on: Boolean) {
        if (on && orientations == null) {
            orientations = object : OrientationEventListener(context) {
                override fun onOrientationChanged(degrees: Int) {
                    if (degrees == ORIENTATION_UNKNOWN) return
                    still?.targetRotation = when (degrees) {
                        in 45 until 135 -> Surface.ROTATION_270
                        in 135 until 225 -> Surface.ROTATION_180
                        in 225 until 315 -> Surface.ROTATION_90
                        else -> Surface.ROTATION_0
                    }
                }
            }.also { it.enable() }
        } else if (!on) {
            orientations?.disable()
            orientations = null
        }
    }

    /** Binds the lens in use to the viewfinder on screen: its picture, its RAW shots and the instruments' frames. */
    private fun bind() {
        val provider = provider ?: return
        val lens = lens ?: return
        val view = viewfinder ?: return
        val owner = Host.activity as? LifecycleOwner ?: return
        if (!running) return
        if (bound?.first === lens && bound?.second === view && camera != null) return
        provider.unbindAll()
        camera = null
        last = null
        val shape = ResolutionSelector.Builder().setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY).build()
        val preview = Preview.Builder()
            .setResolutionSelector(shape)
            .build()
        preview.surfaceProvider = view.surfaceProvider
        // Every lens through the phone's own camera, switched by zoom as its camera app does: CameraX
        // sizes a lens's own streams by the logical camera's (the Pixel's ultrawide then gave a
        // 1920×1080 RAW frame that DngCreator refused).
        val still = ImageCapture.Builder()
            .setOutputFormat(ImageCapture.OUTPUT_FORMAT_RAW)
            .setCaptureMode(ImageCapture.CAPTURE_MODE_MINIMIZE_LATENCY)
            .setTargetRotation(view.display?.rotation ?: Surface.ROTATION_0)
            .camera2Interop {
                // The lens's shading, written into the DNG for the engine to correct.
                setStillCaptureRequestOption(CaptureRequest.STATISTICS_LENS_SHADING_MAP_MODE, CameraMetadata.STATISTICS_LENS_SHADING_MAP_MODE_ON)
                setStillCaptureCallback(workThread, stills)
            }
            .build()
        val meter = ImageAnalysis.Builder()
            .setResolutionSelector(ResolutionSelector.Builder()
                .setAspectRatioStrategy(AspectRatioStrategy.RATIO_4_3_FALLBACK_AUTO_STRATEGY)
                .setResolutionStrategy(ResolutionStrategy(Size(320, 240), ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER))
                .build())
            .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
            .setOutputImageFormat(ImageAnalysis.OUTPUT_IMAGE_FORMAT_YUV_420_888)
            .build()
            .also { it.setAnalyzer(meterThread) { frame -> frame.use { measure(it) } } }
        fun session(vararg cases: UseCase) = SessionConfig.Builder(cases.toList())
            .camera2Interop { setRepeatingCaptureCallback(workThread, watching) }
            .build()
        camera = try {
            provider.bindToLifecycle(owner, lens.camera.toCameraSelector(), session(preview, still, meter))
        } catch (e: IllegalArgumentException) {
            // A lens that can't give its RAW frames beside the instruments' still gives a viewfinder and its shots.
            Log.w("Oscuru", "Camera: ${lens.id} without live frames for the instruments", e)
            provider.bindToLifecycle(owner, lens.camera.toCameraSelector(), session(preview, still))
        }
        this.still = still
        bound = lens to view
        Log.i("Oscuru", "Camera: bound ${lens.id}, RAW ${still.resolutionInfo?.resolution} (sensor gives ${lens.rawSize}), viewfinder ${preview.resolutionInfo?.resolution}")
        Log.i("Oscuru", "Camera: ${lens.id} bound")
        camera?.let { camera ->
            val range = camera.cameraInfo.zoomState.value
            val ratio = lens.label.toFloat().let { if (range == null) it else it.coerceIn(range.minZoomRatio, range.maxZoomRatio) }
            Log.i("Oscuru", "Camera: zoom ${ratio}× (the camera allows ${range?.minZoomRatio}–${range?.maxZoomRatio})")
            camera.cameraControl.setZoomRatio(ratio)
        }
        options()
        applyBias()
    }

    private fun unbind() {
        provider?.unbindAll()
        camera = null
        still = null
        bound = null
    }

    /** What the person set by hand, for the viewfinder and the shots alike (CameraX copies it into each shot). */
    private fun options(override: Pair<Long, Int>? = null): com.google.common.util.concurrent.ListenableFuture<Void>? {
        val camera = camera ?: return null
        val lens = lens ?: return null
        val shown = last
        val exposure = override ?: if (time != null || iso != null) {
            (time ?: shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) to (iso ?: shown?.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100)
        } else null
        val position = focus?.takeIf { lens.nearest > 0 }
        return camera.cameraControl.applyCamera2InteropAsync {
            if (exposure != null) {
                // Camera2 cannot leave one to the camera beside the other: what isn't set holds where it was.
                setCaptureRequestOption(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF)
                setCaptureRequestOption(CaptureRequest.SENSOR_EXPOSURE_TIME, exposure.first)
                setCaptureRequestOption(CaptureRequest.SENSOR_SENSITIVITY, exposure.second)
                setCaptureRequestOption(CaptureRequest.SENSOR_FRAME_DURATION, max(exposure.first, lens.shortestFrame))
            } else {
                clearCaptureRequestOption(CaptureRequest.CONTROL_AE_MODE)
                clearCaptureRequestOption(CaptureRequest.SENSOR_EXPOSURE_TIME)
                clearCaptureRequestOption(CaptureRequest.SENSOR_SENSITIVITY)
                clearCaptureRequestOption(CaptureRequest.SENSOR_FRAME_DURATION)
            }
            if (position != null) {
                setCaptureRequestOption(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_OFF)
                setCaptureRequestOption(CaptureRequest.LENS_FOCUS_DISTANCE, (lens.nearest * (1 - position)).toFloat())
            } else {
                clearCaptureRequestOption(CaptureRequest.CONTROL_AF_MODE)
                clearCaptureRequestOption(CaptureRequest.LENS_FOCUS_DISTANCE)
            }
        }
    }

    private fun applyBias() {
        val camera = camera ?: return
        val state = camera.cameraInfo.exposureState
        if (!state.isExposureCompensationSupported) return
        val step = state.exposureCompensationStep.toDouble().takeIf { it > 0 } ?: return
        val range = state.exposureCompensationRange
        camera.cameraControl.setExposureCompensationIndex((bias / step).roundToInt().coerceIn(range.lower, range.upper))
    }

    /** Focuses and meters on a point of the viewfinder (0…1 across and down, as it is on screen). */
    private fun focusAt(x: Double, y: Double) {
        val camera = camera ?: return
        val view = viewfinder ?: return
        val lens = lens ?: return
        if (focus != null) {
            focus = null
            options()
        }
        var flags = 0
        if (lens.nearest > 0) flags = flags or FocusMeteringAction.FLAG_AF
        if (time == null && iso == null) flags = flags or FocusMeteringAction.FLAG_AE
        if (flags == 0) return
        val point = view.meteringPointFactory.createPoint((x * view.width).toFloat(), (y * view.height).toFloat())
        camera.cameraControl.startFocusAndMetering(FocusMeteringAction.Builder(point, flags).disableAutoCancel().build())
    }

    /** Applies what Swift says is set: a time or an ISO set holds the other where it is. */
    private fun apply(id: Int, json: JSONObject) {
        val lens = lens ?: return fail(id, "no lens")
        val wantsTime = if (json.isNull("time") || !json.has("time")) null else json.getDouble("time")
        val wantsISO = if (json.isNull("iso") || !json.has("iso")) null else json.getDouble("iso")
        val shown = last
        if (wantsTime == null && wantsISO == null) {
            time = null
            iso = null
        } else {
            time = (wantsTime ?: (shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) / 1e9)
                .coerceIn(lens.times.start, lens.times.endInclusive).let { (it * 1e9).toLong() }
            iso = (wantsISO ?: (shown?.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100).toDouble())
                .coerceIn(lens.isos.start, lens.isos.endInclusive).roundToInt()
        }
        options()
        last(id, exposure())
    }

    // MARK: Readings and live frames

    /** The viewfinder's frames as the camera took them: the lens's own, for a lens of a logical camera. */
    private val watching = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, result: TotalCaptureResult) {
            last = result
            read()
        }
    }

    private fun read() {
        val id = observer ?: return
        val result = last ?: return
        val lens = bound?.first ?: return
        val now = System.nanoTime()
        if (now - lastReading < 120_000_000L) return
        lastReading = now
        val time = result.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: return
        val distance = result.get(CaptureResult.LENS_FOCUS_DISTANCE) ?: 0f
        val reading = JSONObject()
            .put("aperture", (result.get(CaptureResult.LENS_APERTURE) ?: lens.apertures.first()).toDouble())
            .put("time", time / 1e9)
            .put("iso", (result.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100).toDouble())
            .put("offset", offset)
            .put("focus", if (lens.nearest > 0) ((1 - distance / lens.nearest) * 100).roundToInt() / 100.0 else 1.0)
        reply(id, JSONObject().put("reading", reading))
    }

    /** How far the live picture is from a mid grey, in stops, while the exposure is set by hand. */
    @Volatile private var offset = 0.0
    /** The live picture's mean level on screen (its luma, 0 to 1), as the camera showed it. */
    @Volatile private var shown = 0.0

    /**
     * The BaselineExposure (EV) at which the engine opens a RAW frame of mean light `raw` as bright
     * as a viewfinder of mean level `shown`. The engine's default rendering, measured on three Pixel
     * shots: a photo of mean light L opens at a mean screen level S with
     * ln S = -0.1520 (ln L)² - 0.2115 ln L - 0.2346, rising up to L of about 0.5.
     */
    private fun baseline(raw: Double, shown: Double): Double {
        val (a, b, c) = Triple(-0.1519642, -0.21151978, -0.23457123)
        val discriminant = b * b - 4 * a * (c - ln(shown))
        val light = kotlin.math.exp(if (discriminant < 0) -b / (2 * a) else (-b + kotlin.math.sqrt(discriminant)) / (2 * a))
        return (ln(light / raw) / ln(2.0)).coerceIn(-2.0, 4.0)
    }

    /**
     * The RAW frame's mean light, 0 at black and 1 at white, from every 16th 2×2 block of photosites.
     * Null for a frame not stored as 16-bit samples.
     */
    private fun rawLevel(image: android.media.Image, metadata: CaptureResult, lens: Lens): Double? {
        val plane = image.planes.firstOrNull() ?: return null
        if (plane.pixelStride != 2) return null
        val buffer = plane.buffer.duplicate().order(java.nio.ByteOrder.LITTLE_ENDIAN)
        val black = metadata.get(CaptureResult.SENSOR_DYNAMIC_BLACK_LEVEL)?.average()
            ?: lens.characteristics.get(CameraCharacteristics.SENSOR_BLACK_LEVEL_PATTERN)?.let { pattern -> (0 until 4).map { pattern.getOffsetForIndex(it % 2, it / 2) }.average() }
            ?: 0.0
        val white = (metadata.get(CaptureResult.SENSOR_DYNAMIC_WHITE_LEVEL) ?: lens.characteristics.get(CameraCharacteristics.SENSOR_INFO_WHITE_LEVEL) ?: 1023).toDouble()
        var sum = 0.0
        var count = 0
        for (y in 0 until image.height - 1 step 16) for (x in 0 until image.width - 1 step 16) {
            val at = y * plane.rowStride + x * 2
            val quad = (buffer.getShort(at).toInt() and 0xffff) + (buffer.getShort(at + 2).toInt() and 0xffff) +
                (buffer.getShort(at + plane.rowStride).toInt() and 0xffff) + (buffer.getShort(at + plane.rowStride + 2).toInt() and 0xffff)
            sum += (quad / 4.0 - black) / (white - black)
            count++
        }
        return if (count > 0) sum / count else null
    }

    /** A live frame, for the histogram and the blown-highlight marks: its luma and its chroma planes. */
    private fun measure(image: ImageProxy) {
        val now = System.nanoTime()
        if (now - lastStatistics < 120_000_000L) return
        lastStatistics = now
        val id = observer ?: return
        val width = image.width
        val height = image.height
        val planes = image.planes.map { plane -> Triple(ByteArray(plane.buffer.remaining()).also { plane.buffer.get(it) }, plane.rowStride, plane.pixelStride) }
        val (lumaPlane, lumaRow, _) = planes[0]
        val lumaBytes = lumaPlane.copyOf(min(lumaPlane.size, lumaRow * (height - 1) + width))
        // Cb and Cr side by side at half size, as the iPhone's frames come (Android's planes may be apart or interleaved).
        val (cbBytes, cbRow, cbStride) = planes[1]
        val (crBytes, crRow, crStride) = planes[2]
        val chromaBytes = ByteArray(width * (height / 2))
        for (y in 0 until height / 2) {
            val row = y * width
            for (x in 0 until width / 2) {
                chromaBytes[row + 2 * x] = cbBytes.getOrElse(y * cbRow + x * cbStride) { 0 }
                chromaBytes[row + 2 * x + 1] = crBytes.getOrElse(y * crRow + x * crStride) { 0 }
            }
        }
        var sum = 0.0
        var levels = 0.0
        var count = 0
        for (y in 0 until height step 8) for (x in 0 until width step 8) {
            val level = (lumaBytes[y * lumaRow + x].toInt() and 0xff) / 255.0
            levels += level
            sum += if (level <= 0.04045) level / 12.92 else ((level + 0.055) / 1.055).pow(2.4)
            count++
        }
        shown = levels / max(count, 1)
        val light = sum / max(count, 1)
        offset = if (time != null || iso != null) (ln(max(light, 1e-4) / 0.18) / ln(2.0) * 10).roundToInt() / 10.0 else 0.0
        val json = JSONObject().put("statistics", JSONObject()
            .put("width", width).put("height", height).put("lumaRow", lumaRow).put("chromaRow", width)
            .put("lumaBytes", lumaBytes.size))
        reply(id, json, lumaBytes + chromaBytes)
    }

    // MARK: Shots

    /** A shot: its DNG, and the time and ISO it was taken at. */
    class Shot(val dng: ByteArray, val time: Long, val iso: Int)

    /**
     * The shots' frames and the camera's records of them, met by their sensor timestamp (CameraX
     * hands over the frame; the record, for DngCreator, comes from the still capture's callback).
     * Both on the work thread.
     */
    private val records = ArrayDeque<CaptureResult>()
    private val waiting = mutableMapOf<Long, (CaptureResult) -> Unit>()

    private val stills = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, total: TotalCaptureResult) {
            val result: CaptureResult = total
            val timestamp = result.get(CaptureResult.SENSOR_TIMESTAMP) ?: return
            waiting.remove(timestamp)?.let { return it(result) }
            records.addLast(result)
            while (records.size > 8) records.removeFirst()
        }
    }

    /** The camera's record of the frame taken at `timestamp`, as soon as there is one. On the work thread. */
    private fun record(timestamp: Long, found: (CaptureResult) -> Unit) {
        records.firstOrNull { it.get(CaptureResult.SENSOR_TIMESTAMP) == timestamp }?.let {
            records.remove(it)
            return found(it)
        }
        waiting[timestamp] = found
    }

    /** One RAW frame, as a DNG; `started` once the shutter has closed. Answers on the main thread. */
    @androidx.annotation.OptIn(ExperimentalGetImage::class)
    private fun shoot(started: () -> Unit, done: (Result<Shot>) -> Unit) {
        val still = still ?: return done(Result.failure(IllegalStateException("The camera isn't running")))
        val lens = lens!!
        val began = System.nanoTime()
        still.takePicture(workThread, object : ImageCapture.OnImageCapturedCallback() {
            override fun onCaptureStarted() {
                main.post(started)
            }

            override fun onCaptureSuccess(image: ImageProxy) {
                val timestamp = image.imageInfo.timestamp
                val degrees = image.imageInfo.rotationDegrees
                record(timestamp) { metadata ->
                    val outcome = try {
                        // The sensor that took it: the one the camera says was active, else the lens's or the camera's own.
                        val taken = metadata.get(CaptureResult.LOGICAL_MULTI_CAMERA_ACTIVE_PHYSICAL_ID)
                        fun fits(c: CameraCharacteristics): Boolean {
                            val pixels = c.get(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE)
                            val active = c.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)
                            return (pixels?.width == image.width && pixels.height == image.height) ||
                                (active?.width() == image.width && active.height() == image.height)
                        }
                        val candidates = listOfNotNull(taken?.let { manager.getCameraCharacteristics(it) }, lens.characteristics, manager.getCameraCharacteristics(lens.camera))
                        val characteristics = candidates.firstOrNull(::fits)
                        Log.i("Oscuru", "Camera: ${image.width}×${image.height} RAW frame from sensor ${taken ?: "?"} on ${lens.id}${if (characteristics == null) ", which fits no sensor" else ""}")
                        characteristics ?: throw IllegalStateException("The camera gave a ${image.width}×${image.height} RAW frame that fits none of its sensors")
                        val out = ByteArrayOutputStream(image.width * image.height * 2 + 65536)
                        DngCreator(characteristics, metadata).use { creator ->
                            // EXIF's numbers: 6 turned 90°, 3 turned 180°, 8 turned 270°, 1 upright.
                            creator.setOrientation(when (degrees) { 90 -> 6; 180 -> 3; 270 -> 8; else -> 1 })
                            creator.writeImage(out, image.image!!)
                        }
                        val time = metadata.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 0L
                        val iso = metadata.get(CaptureResult.SENSOR_SENSITIVITY) ?: 0
                        // A Pixel meters its RAW frames up to three stops darker than the picture it shows,
                        // and raises its own pictures afterwards by more than it reports. The DNG's
                        // BaselineExposure opens the photo as bright as the viewfinder showed it; the
                        // samples are left as taken.
                        val raw = rawLevel(image.image!!, metadata, lens)
                        val seen = shown
                        val baseline = if (raw != null && raw > 0 && seen > 0) baseline(raw, seen) else 0.0
                        val dng = if (abs(baseline) > 0.05) Dng.withBaselineExposure(out.toByteArray(), baseline) else out.toByteArray()
                        Log.i("Oscuru", "Camera: shot ${image.width}×${image.height} on ${lens.id} at $time ns, ISO $iso, RAW level ${raw?.let { "%.4f".format(java.util.Locale.ROOT, it) }}, viewfinder ${"%.4f".format(java.util.Locale.ROOT, seen)}, baseline ${"%.2f".format(java.util.Locale.ROOT, baseline)} EV, turned $degrees°, ${dng.size / 1_000_000} MB DNG in ${(System.nanoTime() - began) / 1_000_000} ms")
                        Result.success(Shot(dng, time, iso))
                    } catch (e: Throwable) {
                        // DngCreator throws AssertionError, not only exceptions: never lose the app over a shot.
                        Log.w("Oscuru", "Camera: could not write the DNG", e)
                        Result.failure(e)
                    } finally {
                        image.close()
                    }
                    main.post { done(outcome) }
                }
            }

            override fun onError(exception: ImageCaptureException) {
                Log.w("Oscuru", "Camera: the shot failed", exception)
                main.post { done(Result.failure(exception)) }
            }
        })
    }

    private fun capture(id: Int) {
        shoot({ reply(id, JSONObject().put("shutter", true)) }) { result ->
            result.fold({ last(id, JSONObject(), it.dng) }, { fail(id, it.message ?: "The shot failed") })
        }
    }

    /**
     * `count` frames at the exposure the camera has now: with a `bracket`, round three exposures
     * (as set, that many stops less light, as many more), the time changing and the ISO only where
     * the time reaches the lens's limit; with an `interval`, that many seconds apart.
     */
    private fun burst(id: Int, count: Int, bracket: Double, interval: Double) {
        val lens = lens ?: return fail(id, "no lens")
        val shown = last ?: return fail(id, "the camera hasn't started")
        val baseTime = (time ?: shown.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) / 1e9
        val baseISO = (iso ?: shown.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100).toDouble()
        val started = System.nanoTime()
        fun exposure(index: Int): Pair<Long, Int> {
            val stops = bracket * listOf(0.0, -1.0, 1.0)[index % 3]
            val wanted = baseTime * 2.0.pow(stops)
            val taken = wanted.coerceIn(lens.times.start, lens.times.endInclusive)
            val sensitivity = (baseISO * wanted / taken).coerceIn(lens.isos.start, lens.isos.endInclusive)
            return (taken * 1e9).toLong() to sensitivity.roundToInt()
        }
        fun finish() {
            // Back to what the person set.
            options()
            last(id)
        }
        fun next(index: Int) {
            if (index == count) return finish()
            val at = (System.nanoTime() - started) / 1e9
            val frame = exposure(index)
            val set = options(frame) ?: return fail(id, "The camera isn't running")
            set.addListener({
                shoot({}) { result ->
                    result.fold({ shot ->
                        reply(id, JSONObject().put("frame", index + 1).put("at", at)
                            .put("time", if (shot.time > 0) shot.time / 1e9 else frame.first / 1e9)
                            .put("iso", if (shot.iso > 0) shot.iso.toDouble() else frame.second.toDouble()), shot.dng)
                        if (interval > 0) main.postDelayed({ next(index + 1) }, (interval * 1000).toLong()) else next(index + 1)
                    }, {
                        // What was taken before something went wrong is still a picture.
                        options()
                        if (index == 0) fail(id, it.message ?: "The shot failed") else last(id)
                    })
                }
            }, onMain)
        }
        next(0)
    }
}
