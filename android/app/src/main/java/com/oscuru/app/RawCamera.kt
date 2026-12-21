package com.oscuru.app

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureFailure
import android.hardware.camera2.CaptureRequest
import android.hardware.camera2.CaptureResult
import android.hardware.camera2.DngCreator
import android.hardware.camera2.TotalCaptureResult
import android.hardware.camera2.params.MeteringRectangle
import android.hardware.camera2.params.OutputConfiguration
import android.hardware.camera2.params.SessionConfiguration
import android.media.Image
import android.media.ImageReader
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import android.util.Size
import android.view.OrientationEventListener
import android.view.Surface
import android.view.SurfaceHolder
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.Executor
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.math.roundToInt

/**
 * The phone's camera, through Camera2, for the shared Swift's `Camera` (OscuruAndroid/AndroidCamera.swift):
 * Swift decides what the person set and when to shoot; this runs the camera and hands back what it
 * did. Shots are the sensor's RAW frames with nothing done to them, written as DNG by Android's own
 * DngCreator with the characteristics of the sensor that took them and its shading map.
 *
 * Lenses: each back camera that gives RAW. A logical camera (one made of several, as on Pixels)
 * stands for its own main lens, and each of its other lenses is offered by itself, its streams
 * asked of that lens alone at that lens's own sizes. (CameraX can't: it sizes a lens's streams by
 * the logical camera's, and zooming keeps the Pixel on its main sensor while RAW runs.) The crops
 * a Pixel also lists as cameras (its 2× and 9×) are left out.
 *
 * The viewfinder is a SurfaceView (CameraScreen's) at the lens's preview size: Android turns the
 * frames upright in it, so nothing here transforms them.
 *
 * Calls (`"call": "camera"`), each answered on the main thread, where the camera runs:
 * `access`, `configure`, `observe` (stays open: readings and live frames for the instruments),
 * `start`, `stop`, `use`, `focusAt`, `focus`, `bias`, `apply`, `capture`, `burst`.
 */
@SuppressLint("MissingPermission")
object RawCamera {
    private lateinit var context: Context
    private val main = Handler(Looper.getMainLooper())
    private val onMain = Executor { main.post(it) }
    /** The instruments' frames are measured on a thread of their own, so the camera never waits for them. */
    private val meterHandler = Handler(HandlerThread("Oscuru camera meter").apply { start() }.looper)
    /** The shots' frames and the camera's records of them, met and written as DNG away from the main thread. */
    private val rawHandler = Handler(HandlerThread("Oscuru camera").apply { start() }.looper)
    /**
     * The camera closed and opened away from the main thread, in order: closing waits for the camera
     * (about 150 ms on the Pixel 10 Pro), which held up whatever the app did next on the main thread
     * (the photo opened from the camera's last shot); an opening waits for the closing before it.
     */
    private val control = Handler(HandlerThread("Oscuru camera control").apply { start() }.looper)
    private val manager by lazy { context.getSystemService(CameraManager::class.java) }

    /** Asks for camera access over the activity; answers with whether it was given. Set by MainActivity. */
    var ask: ((Boolean) -> Unit) -> Unit = { it(false) }

    class Lens(
        val id: String, val camera: String, val physical: String?, val zoom: Double,
        val characteristics: CameraCharacteristics,
    ) {
        // Long lenses by whole numbers, as phones name them (the Pixel's telephoto is 4.6×: "5").
        val label: String get() = (if (zoom < 0.8) 0.5 else if (zoom >= 3) zoom.roundToInt().toDouble() else (zoom * 2).roundToInt() / 2.0).let { if (it == it.toInt().toDouble()) "${it.toInt()}" else "$it" }
        private val map get() = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
        val rawSize: Size get() = map.getOutputSizes(ImageFormat.RAW_SENSOR).maxBy { it.width.toLong() * it.height }
        /** The viewfinder's frames: the RAW frame's shape, as large as a phone screen shows. */
        val previewSize: Size get() {
            val aspect = rawSize.width.toDouble() / rawSize.height
            return map.getOutputSizes(SurfaceHolder::class.java)
                .filter { abs(it.width.toDouble() / it.height - aspect) < 0.02 && it.width <= 1920 }
                .maxByOrNull { it.width.toLong() * it.height } ?: Size(1440, 1080)
        }
        /** The instruments' frames: small, the RAW frame's shape. */
        val meterSize: Size get() {
            val aspect = rawSize.width.toDouble() / rawSize.height
            return map.getOutputSizes(ImageFormat.YUV_420_888)
                .filter { abs(it.width.toDouble() / it.height - aspect) < 0.02 && it.width >= 240 }
                .minByOrNull { it.width.toLong() * it.height } ?: Size(320, 240)
        }
        val nearest: Float get() = characteristics.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f
        val times: ClosedFloatingPointRange<Double> get() =
            characteristics.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)?.let { it.lower / 1e9..it.upper / 1e9 } ?: (1.0 / 8000)..1.0
        val isos: ClosedFloatingPointRange<Double> get() =
            characteristics.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)?.let { it.lower.toDouble()..it.upper.toDouble() } ?: 50.0..3200.0
        /** The shortest time a frame can take with the RAW stream running (a time set shorter still takes this long). */
        val shortestFrame: Long get() = map.getOutputMinFrameDuration(ImageFormat.RAW_SENSOR, rawSize)
        val apertures: FloatArray get() = characteristics.get(CameraCharacteristics.LENS_INFO_AVAILABLE_APERTURES) ?: floatArrayOf(1.8f)
        val orientation: Int get() = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        /** The sensor's active area, where focus and metering regions are placed. */
        val sensor: Rect get() = characteristics.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE) ?: Rect(0, 0, rawSize.width, rawSize.height)
    }

    private var lenses = listOf<Lens>()
    private var lens: Lens? = null
    private var running = false

    /** The size the viewfinder's surface should have for the lens in use; CameraScreen sets it. */
    var previewSize by mutableStateOf<Size?>(null)
        private set
    private var surface: Surface? = null
    private var surfaceSize: Size? = null

    private var device: CameraDevice? = null
    private var opening = false
    private var session: CameraCaptureSession? = null
    /** What the running session was made for. */
    private var made: Pair<Lens, Surface>? = null
    private var raw: ImageReader? = null
    private var meter: ImageReader? = null
    /**
     * The viewfinder's own RAW frames, the newest last, and the camera's record of each by its
     * timestamp: a shot is the frame the sensor had just taken when the shutter was tapped (zero
     * shutter lag), rather than one asked for then, which waited for the frames already in the
     * camera's pipeline (about a quarter of a second on the Pixel 10 Pro, more in the dark).
     * Frames on the RAW thread, records on the main thread: both under `streamLock`.
     */
    private val streamLock = Any()
    private val streamed = ArrayDeque<Image>()
    private val records = LinkedHashMap<Long, CaptureResult>()
    /** Whether DngCreator has been used once in this process. */
    private var dngReady = false
    /** Whether the viewfinder's request takes RAW frames too (not when the camera refuses it). */
    @Volatile private var streaming = false
    /** A shot asked for on its own (an exposure of its own): the frame with its timestamp goes to it. */
    private var awaiting: Pair<Long?, (Image) -> Unit>? = null

    // What the person set: nil is the camera's.
    private var time: Long? = null
    private var iso: Int? = null
    private var bias = 0.0
    /** A focus set by hand, as a lens position (0 nearest, 1 farthest). */
    private var focus: Double? = null
    /** Where the person tapped, for focus and metering. */
    private var region: MeteringRectangle? = null
    /** What the camera is doing now, from the latest frame. */
    @Volatile private var last: CaptureResult? = null
    @Volatile private var observer: Int? = null
    private var lastReading = 0L
    private var lastStatistics = 0L
    private var orientations: OrientationEventListener? = null
    /** How the phone is held, in degrees clockwise from upright. */
    @Volatile private var held = 0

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
                    open()
                    last(id)
                }
                "stop" -> {
                    running = false
                    watchOrientation(false)
                    close()
                    last(id)
                }
                "use" -> use(id, json.getString("lens"))
                "focusAt" -> {
                    focusAt(json.getDouble("x"), json.getDouble("y"))
                    last(id)
                }
                "focus" -> {
                    focus = if (json.isNull("position")) null else json.getDouble("position")
                    // By hand, or handed back to the camera's continuous focus over the whole frame: the tapped point goes.
                    region = null
                    repeat()
                    last(id)
                }
                "bias" -> {
                    bias = json.getDouble("bias")
                    repeat()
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
        return whole.map { (camera, physical) ->
            val characteristics = manager.getCameraCharacteristics(physical ?: camera)
            val zoom = fullFrame(characteristics) / reference
            Lens(if (physical == null) camera else "$camera:$physical", camera, physical, if (abs(zoom - 1) < 0.05) 1.0 else zoom, characteristics)
        }.distinctBy { it.label }.sortedBy { it.zoom }
    }

    private fun configure(id: Int) {
        // A camera opened again starts on the camera's own exposure and focus.
        time = null
        iso = null
        focus = null
        region = null
        lenses = findLenses()
        lens = lenses.firstOrNull { it.zoom == 1.0 } ?: lenses.firstOrNull()
        val json = JSONObject()
            .put("lenses", JSONArray(lenses.map { JSONObject().put("id", it.id).put("label", it.label).put("zoom", it.zoom) }))
            .put("rotation", lens?.orientation ?: 90)
        lens?.let { json.put("lens", it.id).put("limits", limits(it)) }
        Log.i("Oscuru", "Camera: lenses ${lenses.joinToString { "${it.id} ${it.label}× RAW ${it.rawSize}, viewfinder ${it.previewSize}, meter ${it.meterSize}" }}")
        open()
        last(id, json)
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
        region = null
        open()
        last(id, JSONObject().put("limits", limits(next)).put("exposure", exposure()))
    }

    private fun exposure() = JSONObject().apply {
        time?.let { put("time", it / 1e9) }
        iso?.let { put("iso", it) }
    }

    // MARK: The camera

    private fun watchOrientation(on: Boolean) {
        if (on && orientations == null) {
            orientations = object : OrientationEventListener(context) {
                override fun onOrientationChanged(degrees: Int) {
                    if (degrees != ORIENTATION_UNKNOWN) held = ((degrees + 45) / 90 * 90) % 360
                }
            }.also { it.enable() }
        } else if (!on) {
            orientations?.disable()
            orientations = null
        }
    }

    /** The viewfinder's surface is there at `size`, or gone. From the main thread (SurfaceHolder's callbacks). */
    fun viewfinder(surface: Surface?, size: Size?) {
        if (surface == null) {
            // Nothing may draw into a surface after its holder says it's gone.
            close()
            this.surface = null
            surfaceSize = null
            return
        }
        this.surface = surface
        surfaceSize = size
        open()
    }

    /** Opens the camera for the lens in use, once the viewfinder's surface has that lens's preview size. */
    private fun open() {
        val lens = lens ?: return
        if (!running) return
        if (previewSize != lens.previewSize) {
            // CameraScreen sizes the surface; its holder calls back with the new size.
            previewSize = lens.previewSize
            return
        }
        if (surface == null || surfaceSize != lens.previewSize || opening) return
        val device = device
        if (device != null && device.id == lens.camera) return createSession()
        close()
        opening = true
        control.post { openCamera(lens) }
    }

    /** On the control thread, once any closing before it is done. */
    private fun openCamera(lens: Lens) {
        try {
            manager.openCamera(lens.camera, onMain, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    opening = false
                    this@RawCamera.device = camera
                    Log.i("Oscuru", "Camera: ${camera.id} opened")
                    if (!running || surface == null) return close()
                    createSession()
                }

                override fun onDisconnected(camera: CameraDevice) {
                    opening = false
                    Log.w("Oscuru", "Camera: ${camera.id} disconnected")
                    camera.close()
                    if (this@RawCamera.device === camera) forget()
                }

                override fun onError(camera: CameraDevice, error: Int) {
                    opening = false
                    Log.w("Oscuru", "Camera: error $error on ${camera.id}")
                    camera.close()
                    if (this@RawCamera.device === camera) forget()
                }
            })
        } catch (e: Exception) {
            main.post { opening = false }
            Log.w("Oscuru", "Camera: could not open ${lens.camera}", e)
        }
    }

    private fun createSession(withMeter: Boolean = true) {
        val device = device ?: return
        val lens = lens ?: return
        val surface = surface ?: return
        if (session != null && made?.first === lens && made?.second === surface) return
        made = lens to surface
        session?.close()
        session = null
        last = null
        raw?.close()
        meter?.close()
        meter = null
        val rawSize = lens.rawSize
        dropStreamed()
        // The two newest frames kept, one being written as a shot, one arriving.
        val raw = ImageReader.newInstance(rawSize.width, rawSize.height, ImageFormat.RAW_SENSOR, STREAMED + 2).also { this.raw = it }
        raw.setOnImageAvailableListener({ reader -> arrived(reader) }, rawHandler)
        streaming = true
        val meter = if (withMeter) ImageReader.newInstance(lens.meterSize.width, lens.meterSize.height, ImageFormat.YUV_420_888, 3).apply {
            setOnImageAvailableListener({ reader ->
                // A reader closed meanwhile (the lens changed): that frame is simply not measured.
                try {
                    reader.acquireLatestImage()?.let { measure(it) }
                } catch (e: IllegalStateException) {
                }
            }, meterHandler)
        }.also { this.meter = it } else null
        fun output(surface: Surface) = OutputConfiguration(surface).apply { lens.physical?.let { setPhysicalCameraId(it) } }
        val outputs = listOfNotNull(output(surface), meter?.let { output(it.surface) }, output(raw.surface))
        val started = System.nanoTime()
        val configuration = SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outputs, onMain, object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(configured: CameraCaptureSession) {
                if (this@RawCamera.device !== device || made?.first !== lens || this@RawCamera.surface !== surface) return configured.close()
                session = configured
                Log.i("Oscuru", "Camera: ${lens.id} running in ${(System.nanoTime() - started) / 1_000_000} ms: RAW $rawSize, viewfinder ${lens.previewSize}, meter ${if (meter != null) lens.meterSize else "none"}")
                repeat()
            }

            override fun onConfigureFailed(failed: CameraCaptureSession) {
                if (this@RawCamera.device !== device || made?.first !== lens) return
                made = null
                if (withMeter) {
                    // A lens that can't give the instruments' frames beside its RAW ones still gives a viewfinder and shots.
                    Log.w("Oscuru", "Camera: ${lens.id} can't give RAW, a viewfinder and live frames together; without live frames")
                    createSession(withMeter = false)
                } else {
                    Log.w("Oscuru", "Camera: ${lens.id} can't give RAW with a viewfinder")
                }
            }
        })
        try {
            device.createCaptureSession(configuration)
        } catch (e: Exception) {
            made = null
            Log.w("Oscuru", "Camera: could not start ${lens.id}", e)
        }
    }

    /** Lets go of the camera and its session. */
    private fun close() {
        val session = session
        val device = device
        val raw = raw
        val meter = meter
        made = null
        this.session = null
        this.device = null
        this.raw = null
        this.meter = null
        last = null
        rawHandler.post { dropStreamed() }
        if (session == null && device == null && raw == null && meter == null) return
        control.post {
            val started = System.nanoTime()
            try {
                session?.stopRepeating()
            } catch (e: Exception) {
            }
            session?.close()
            device?.close()
            raw?.close()
            meter?.close()
            if (device != null) Log.i("Oscuru", "Camera: closed in ${(System.nanoTime() - started) / 1_000_000} ms")
        }
    }

    private fun forget() {
        rawHandler.post { dropStreamed() }
        made = null
        session = null
        device = null
        raw?.close()
        raw = null
        meter?.close()
        meter = null
        last = null
    }

    /** A request for the lens in use, with what the person set. */
    /** The longest frame the viewfinder shows: a longer time set is shown at this time with the ISO raised to match. */
    private const val LONGEST_VIEWFINDER_FRAME = 125_000_000L
    /** How many of the viewfinder's newest RAW frames are kept for a shot. */
    private const val STREAMED = 2

    private fun request(template: Int, exposure: Pair<Long, Int>? = null): CaptureRequest.Builder {
        val device = device!!
        val lens = lens!!
        val physical = lens.physical
        val builder = if (physical != null) device.createCaptureRequest(template, setOf(physical)) else device.createCaptureRequest(template)
        val physicalKeys = physical?.let { manager.getCameraCharacteristics(lens.camera).availablePhysicalCameraRequestKeys } ?: emptyList()
        fun <T> set(key: CaptureRequest.Key<T>, value: T) {
            builder.set(key, value)
            if (physical != null && key in physicalKeys) builder.setPhysicalCameraKey(key, value, physical)
        }
        // The viewfinder shows exactly the shot's frame: no stabilizing crop (the Pixel's preview template has one).
        set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, CameraMetadata.CONTROL_VIDEO_STABILIZATION_MODE_OFF)
        val shown = last
        var manual = exposure ?: if (time != null || iso != null) {
            (time ?: shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) to (iso ?: shown?.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100)
        } else null
        if (template == CameraDevice.TEMPLATE_PREVIEW) manual = manual?.let { (t, i) ->
            // A viewfinder of 15-second frames can't be framed with: as bright, at a frame a live view can take.
            if (t <= LONGEST_VIEWFINDER_FRAME) t to i
            else LONGEST_VIEWFINDER_FRAME to (i.toDouble() * t / LONGEST_VIEWFINDER_FRAME).coerceIn(lens.isos.start, lens.isos.endInclusive).roundToInt()
        }
        if (manual != null) {
            // Camera2 cannot leave one to the camera beside the other: what isn't set holds where it was.
            set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF)
            set(CaptureRequest.SENSOR_EXPOSURE_TIME, manual.first)
            set(CaptureRequest.SENSOR_SENSITIVITY, manual.second)
            // Never shorter than a RAW frame takes, or the camera refuses the request.
            set(CaptureRequest.SENSOR_FRAME_DURATION, max(manual.first, lens.shortestFrame))
        } else {
            set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_ON)
            val step = lens.characteristics.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP)?.toDouble() ?: (1.0 / 3)
            val range = lens.characteristics.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
            val steps = (bias / step).roundToInt().let { if (range != null) it.coerceIn(range.lower, range.upper) else it }
            set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, steps)
            region?.let { set(CaptureRequest.CONTROL_AE_REGIONS, arrayOf(it)) }
        }
        val position = focus
        if (lens.nearest > 0) {
            if (position != null) {
                set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_OFF)
                set(CaptureRequest.LENS_FOCUS_DISTANCE, (lens.nearest * (1 - position)).toFloat())
            } else {
                val modes = lens.characteristics.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES) ?: intArrayOf()
                val mode = if (region != null && CameraMetadata.CONTROL_AF_MODE_AUTO in modes) CameraMetadata.CONTROL_AF_MODE_AUTO
                    else if (CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE in modes) CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                    else CameraMetadata.CONTROL_AF_MODE_AUTO
                set(CaptureRequest.CONTROL_AF_MODE, mode)
                region?.let { set(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(it)) }
            }
        }
        return builder
    }

    /** The viewfinder's frames as the camera took them: the lens's own, for a lens of a logical camera. */
    private val watching = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, result: TotalCaptureResult) {
            val physical = lens?.physical
            val own = physical?.let { result.physicalCameraResults[it] } ?: result
            last = own
            if (!dngReady) {
                // DngCreator's first use loads what it needs (about 130 ms on the Pixel 10 Pro, the
                // first shot's): done with the viewfinder's first record, away from the main thread.
                dngReady = true
                val characteristics = lens?.characteristics
                if (characteristics != null) rawHandler.post {
                    try {
                        DngCreator(characteristics, own).close()
                    } catch (e: Throwable) {
                    }
                }
            }
            if (streaming) own.get(CaptureResult.SENSOR_TIMESTAMP)?.let { stamp ->
                synchronized(streamLock) {
                    records[stamp] = own
                    while (records.size > 8) records.remove(records.keys.first())
                }
            }
            read()
        }
    }

    /** The viewfinder's frames, with what is set now. */
    private fun repeat() {
        val session = session ?: return
        val surface = surface ?: return
        try {
            val builder = request(CameraDevice.TEMPLATE_PREVIEW)
            builder.addTarget(surface)
            meter?.let { builder.addTarget(it.surface) }
            val raw = raw
            if (streaming && raw != null) {
                builder.addTarget(raw.surface)
                shading(builder)
                try {
                    session.setRepeatingRequest(builder.build(), watching, main)
                    return
                } catch (e: Exception) {
                    // Shots are then asked for when tapped.
                    Log.w("Oscuru", "Camera: the viewfinder can't take RAW frames too; shots wait for their own frame", e)
                    streaming = false
                    builder.removeTarget(raw.surface)
                }
            }
            session.setRepeatingRequest(builder.build(), watching, main)
        } catch (e: Exception) {
            Log.w("Oscuru", "Camera: the viewfinder stopped", e)
        }
    }

    /** Focuses and meters on a point of the viewfinder (0…1 across and down, the phone upright). */
    private fun focusAt(x: Double, y: Double) {
        val lens = lens ?: return
        val session = session ?: return
        focus = null
        // The sensor lies on its side: the point turned back by the sensor's orientation.
        val (u, v) = when (lens.orientation) {
            90 -> y to 1 - x
            180 -> 1 - x to 1 - y
            270 -> 1 - y to x
            else -> x to y
        }
        val area = lens.sensor
        val half = (min(area.width(), area.height()) * 0.08).roundToInt()
        val cx = (u * area.width()).roundToInt()
        val cy = (v * area.height()).roundToInt()
        region = MeteringRectangle(
            Rect(max(0, cx - half), max(0, cy - half), min(area.width() - 1, cx + half), min(area.height() - 1, cy + half)),
            MeteringRectangle.METERING_WEIGHT_MAX - 1,
        )
        repeat()
        if (lens.nearest > 0) {
            try {
                val trigger = request(CameraDevice.TEMPLATE_PREVIEW)
                surface?.let { trigger.addTarget(it) }
                trigger.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START)
                lens.physical?.let { trigger.setPhysicalCameraKey(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START, it) }
                session.capture(trigger.build(), watching, main)
            } catch (e: Exception) {
                Log.w("Oscuru", "Camera: could not focus", e)
            }
        }
    }

    /**
     * Applies what Swift says is set. Camera2 has no ISO left to the camera beside a time set by hand
     * (or the other way round): setting one (`holding`) holds the other where it is; handing one back
     * to the camera hands back both, as on the iPhone where its lens can't leave one to the camera.
     */
    private fun apply(id: Int, json: JSONObject) {
        val lens = lens ?: return fail(id, "no lens")
        val wantsTime = if (json.isNull("time") || !json.has("time")) null else json.getDouble("time")
        val wantsISO = if (json.isNull("iso") || !json.has("iso")) null else json.getDouble("iso")
        val holding = json.optBoolean("holding", true)
        val shown = last
        if ((wantsTime == null && wantsISO == null) || (!holding && (wantsTime == null || wantsISO == null))) {
            time = null
            iso = null
        } else {
            time = (wantsTime ?: (shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) / 1e9)
                .coerceIn(lens.times.start, lens.times.endInclusive).let { (it * 1e9).toLong() }
            iso = (wantsISO ?: (shown?.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100).toDouble())
                .coerceIn(lens.isos.start, lens.isos.endInclusive).roundToInt()
        }
        repeat()
        last(id, exposure())
    }

    // MARK: Readings and live frames

    private fun read() {
        val id = observer ?: return
        val result = last ?: return
        val lens = lens ?: return
        val now = System.nanoTime()
        if (now - lastReading < 120_000_000L) return
        lastReading = now
        val time = result.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: return
        val distance = result.get(CaptureResult.LENS_FOCUS_DISTANCE) ?: 0f
        val reading = JSONObject()
            .put("aperture", (if (lens.physical != null || lens.apertures.size == 1) lens.apertures.first() else result.get(CaptureResult.LENS_APERTURE) ?: lens.apertures.first()).toDouble())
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
    /** The live picture's median level on screen (its luma, 0 to 1). */
    @Volatile private var shownMedian = 0.0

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

    /** A live frame, for the histogram and the blown-highlight marks: its luma and its chroma planes. On the meter thread. */
    private fun measure(image: Image) {
        val now = System.nanoTime()
        if (now - lastStatistics < 120_000_000L || observer == null) return image.close()
        lastStatistics = now
        val id = observer ?: return image.close()
        // The planes copied whole and the frame handed straight back, so the camera never waits for a buffer.
        val width = image.width
        val height = image.height
        val planes = image.planes.map { plane -> Triple(ByteArray(plane.buffer.remaining()).also { plane.buffer.get(it) }, plane.rowStride, plane.pixelStride) }
        image.close()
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
        val histogram = IntArray(256)
        for (y in 0 until height step 8) for (x in 0 until width step 8) {
            val byte = lumaBytes[y * lumaRow + x].toInt() and 0xff
            histogram[byte]++
            val level = byte / 255.0
            levels += level
            sum += if (level <= 0.04045) level / 12.92 else ((level + 0.055) / 1.055).pow(2.4)
            count++
        }
        shown = levels / max(count, 1)
        // The middle of the picture, untouched by how bright a lamp or a screen in it is drawn.
        var below = 0
        shownMedian = (0 until 256).first { below += histogram[it]; below * 2 >= count } / 255.0
        val light = sum / max(count, 1)
        offset = if (time != null || iso != null) (ln(max(light, 1e-4) / 0.18) / ln(2.0) * 10).roundToInt() / 10.0 else 0.0
        val json = JSONObject().put("statistics", JSONObject()
            .put("width", width).put("height", height).put("lumaRow", lumaRow).put("chromaRow", width)
            .put("lumaBytes", lumaBytes.size))
        reply(id, json, lumaBytes + chromaBytes)
    }

    // MARK: Shots

    /** A shot: its DNG, and the time and ISO it was taken at. */
    class Shot(val dng: ByteArray, val time: Long, val iso: Int, val viewfinder: Double)

    /** The way up the shot is, for its file, in EXIF's numbers: the sensor's orientation and how the phone was held. */
    private fun exifOrientation(lens: Lens): Int = when ((lens.orientation + held) % 360) {
        90 -> 6
        180 -> 3
        270 -> 8
        else -> 1
    }

    /** The lens's shading, written into the DNG for the engine to correct. */
    private fun shading(builder: CaptureRequest.Builder) {
        builder.set(CaptureRequest.STATISTICS_LENS_SHADING_MAP_MODE, CameraMetadata.STATISTICS_LENS_SHADING_MAP_MODE_ON)
        lens?.physical?.let { builder.setPhysicalCameraKey(CaptureRequest.STATISTICS_LENS_SHADING_MAP_MODE, CameraMetadata.STATISTICS_LENS_SHADING_MAP_MODE_ON, it) }
    }

    /** A RAW frame arrived (RAW thread): a shot's own, or the viewfinder's, kept a moment for a shot. */
    private fun arrived(reader: ImageReader) {
        val image = try { reader.acquireNextImage() } catch (e: IllegalStateException) { null } ?: return
        val waiting = awaiting
        if (waiting != null && waiting.first == image.timestamp) {
            awaiting = null
            return waiting.second(image)
        }
        synchronized(streamLock) {
            streamed.addLast(image)
            while (streamed.size > STREAMED) streamed.removeFirst().close()
        }
    }

    /** RAW thread. */
    private fun dropStreamed() {
        synchronized(streamLock) {
            while (streamed.isNotEmpty()) streamed.removeFirst().close()
            records.clear()
        }
        awaiting = null
    }

    /** The newest viewfinder frame whose record has come, taken out of the kept ones (RAW thread). */
    private fun newestStreamed(): Pair<Image, CaptureResult>? = synchronized(streamLock) {
        val image = streamed.lastOrNull { records.containsKey(it.timestamp) } ?: return@synchronized null
        streamed.remove(image)
        image to records[image.timestamp]!!
    }

    /**
     * One RAW frame at `exposure` (or what is set), as a DNG; `started` once the shutter has
     * closed. With what is set, and the viewfinder showing it as set (not a longer time than a
     * live view takes), the frame is the viewfinder's newest; else one taken now. Answers on the
     * main thread.
     */
    private fun shoot(exposure: Pair<Long, Int>?, fromViewfinder: Boolean, started: () -> Unit, done: (Result<Shot>) -> Unit) {
        val session = session ?: return done(Result.failure(IllegalStateException("The camera isn't running")))
        val lens = lens!!
        val reader = raw ?: return done(Result.failure(IllegalStateException("The camera isn't running")))
        val began = System.nanoTime()
        val orientation = exifOrientation(lens)
        val seen = shown
        val seenMedian = shownMedian
        val asShown = fromViewfinder && exposure == null && streaming && (time ?: 0L) <= LONGEST_VIEWFINDER_FRAME
        var finished = false
        fun finish(outcome: Result<Shot>) {
            finished = true
            main.post { done(outcome) }
        }
        fun write(shot: Image, metadata: CaptureResult) {
            if (finished) return shot.close()
            val outcome = try {
                // DngCreator needs the characteristics of the sensor that took the frame.
                fun fits(c: CameraCharacteristics): Boolean {
                    val pixels = c.get(CameraCharacteristics.SENSOR_INFO_PIXEL_ARRAY_SIZE)
                    val active = c.get(CameraCharacteristics.SENSOR_INFO_PRE_CORRECTION_ACTIVE_ARRAY_SIZE)
                    return (pixels?.width == shot.width && pixels.height == shot.height) ||
                        (active?.width() == shot.width && active.height() == shot.height)
                }
                val characteristics = lens.characteristics.takeIf(::fits)
                    ?: throw IllegalStateException("${lens.label}× gave a ${shot.width}×${shot.height} RAW frame its ${lens.rawSize} sensor can't have")
                val ready = System.nanoTime()
                val out = Dng.Stream(shot.width * shot.height * 2 + 65536)
                DngCreator(characteristics, metadata).use { creator ->
                    creator.setOrientation(orientation)
                    creator.writeImage(out, shot)
                }
                val written = System.nanoTime()
                val time = metadata.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 0L
                val iso = metadata.get(CaptureResult.SENSOR_SENSITIVITY) ?: 0
                // A Pixel meters its RAW frames up to three stops darker than the picture it shows,
                // and raises its own pictures afterwards by more than it reports. The DNG's
                // BaselineExposure opens the photo as bright as the viewfinder showed it; the
                // samples are left as taken. (A shot at an exposure of its own, a bracket's, keeps its own.)
                val rawLevel = rawLevel(shot, metadata, lens)
                val baseline = if (exposure == null && rawLevel != null && rawLevel > 0 && seen > 0) baseline(rawLevel, seen) else 0.0
                val dng = if (abs(baseline) > 0.05) Dng.withBaselineExposure(out.bytes, baseline, out.length) else out.toByteArray()
                Log.i("Oscuru", "Camera: shot ${shot.width}×${shot.height} on ${lens.id} at $time ns, ISO $iso, RAW level ${rawLevel?.let { "%.4f".format(java.util.Locale.ROOT, it) }}, viewfinder ${"%.4f".format(java.util.Locale.ROOT, seen)}, baseline ${"%.2f".format(java.util.Locale.ROOT, baseline)} EV, EXIF orientation $orientation, ${if (asShown) "the viewfinder's frame" else "its own frame"}, ${dng.size / 1_000_000} MB DNG in ${(System.nanoTime() - began) / 1_000_000} ms (frame and record after ${(ready - began) / 1_000_000} ms, DngCreator ${(written - ready) / 1_000_000} ms)")
                Result.success(Shot(dng, time, iso, seenMedian))
            } catch (e: Throwable) {
                // DngCreator throws AssertionError, not only exceptions: never lose the app over a shot.
                Log.w("Oscuru", "Camera: could not write the DNG", e)
                Result.failure(e)
            } finally {
                shot.close()
            }
            finish(outcome)
        }
        if (asShown) {
            rawHandler.post {
                val frame = newestStreamed()
                if (frame == null) {
                    // No frame yet (the camera just started): one of its own.
                    main.post { shootOwn(session, lens, reader, exposure, began, started, ::write, ::finish) }
                    return@post
                }
                main.post(started)
                write(frame.first, frame.second)
            }
            return
        }
        shootOwn(session, lens, reader, exposure, began, started, ::write, ::finish)
    }

    /** A frame asked for now (main thread): its image and its record met on the RAW thread. */
    private fun shootOwn(
        session: CameraCaptureSession, lens: Lens, reader: ImageReader, exposure: Pair<Long, Int>?, began: Long, started: () -> Unit,
        write: (Image, CaptureResult) -> Unit, finish: (Result<Shot>) -> Unit,
    ) {
        val builder = try {
            request(CameraDevice.TEMPLATE_STILL_CAPTURE, exposure)
        } catch (e: Exception) {
            return finish(Result.failure(e))
        }
        builder.addTarget(reader.surface)
        surface?.let { builder.addTarget(it) }
        shading(builder)
        // Both met on the RAW thread: the frame and the camera's record of it.
        var result: CaptureResult? = null
        var image: Image? = null
        var failed = false
        fun meet() {
            val shot = image ?: return
            val metadata = result ?: return
            write(shot, metadata)
        }
        try {
            session.capture(builder.build(), object : CameraCaptureSession.CaptureCallback() {
                override fun onCaptureStarted(session: CameraCaptureSession, request: CaptureRequest, timestamp: Long, frameNumber: Long) {
                    Log.i("Oscuru", "Camera: the shot's exposure started ${(System.nanoTime() - began) / 1_000_000} ms after the tap reached the camera")
                    main.post(started)
                    val take = { taken: Image ->
                        Log.i("Oscuru", "Camera: the shot's frame arrived after ${(System.nanoTime() - began) / 1_000_000} ms")
                        if (failed) taken.close() else {
                            image = taken
                            meet()
                        }
                    }
                    // Its frame may have come first, among the viewfinder's.
                    val early = synchronized(streamLock) { streamed.firstOrNull { it.timestamp == timestamp }?.also { streamed.remove(it) } }
                    if (early != null) take(early) else awaiting = timestamp to take
                }

                override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, total: TotalCaptureResult) {
                    result = lens.physical?.let { total.physicalCameraResults[it] } ?: total
                    meet()
                }

                override fun onCaptureFailed(session: CameraCaptureSession, request: CaptureRequest, failure: CaptureFailure) {
                    if (failed) return
                    failed = true
                    awaiting = null
                    Log.w("Oscuru", "Camera: the camera dropped the shot (reason ${failure.reason})")
                    image?.close()
                    finish(Result.failure(IllegalStateException("The camera dropped the shot")))
                }
            }, rawHandler)
        } catch (e: Exception) {
            Log.w("Oscuru", "Camera: the shot failed", e)
            finish(Result.failure(e))
        }
    }

    private fun capture(id: Int) {
        shoot(null, fromViewfinder = true, { reply(id, JSONObject().put("shutter", true)) }) { result ->
            // The viewfinder's level goes with it: the engine sets the photo as bright (AndroidEngine.matchingBrightness).
            result.fold({ last(id, JSONObject().put("viewfinder", it.viewfinder), it.dng) }, { fail(id, it.message ?: "The shot failed") })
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
        fun exposure(index: Int): Pair<Long, Int>? {
            if (bracket == 0.0 && time == null && iso == null) return null
            val stops = bracket * listOf(0.0, -1.0, 1.0)[index % 3]
            val wanted = baseTime * 2.0.pow(stops)
            val taken = wanted.coerceIn(lens.times.start, lens.times.endInclusive)
            val sensitivity = (baseISO * wanted / taken).coerceIn(lens.isos.start, lens.isos.endInclusive)
            return (taken * 1e9).toLong() to sensitivity.roundToInt()
        }
        fun next(index: Int) {
            if (index == count) return last(id)
            val at = (System.nanoTime() - started) / 1e9
            val frame = exposure(index)
            // A burst's frames are taken from the tap on, each its own.
            shoot(frame, fromViewfinder = false, {}) { result ->
                result.fold({ shot ->
                    reply(id, JSONObject().put("frame", index + 1).put("at", at)
                        .put("time", if (shot.time > 0) shot.time / 1e9 else (frame?.first ?: 0L) / 1e9)
                        .put("iso", if (shot.iso > 0) shot.iso.toDouble() else (frame?.second ?: 0).toDouble()), shot.dng)
                    if (interval > 0) main.postDelayed({ next(index + 1) }, (interval * 1000).toLong()) else next(index + 1)
                }, {
                    // What was taken before something went wrong is still a picture.
                    if (index == 0) fail(id, it.message ?: "The shot failed") else last(id)
                })
            }
        }
        next(0)
    }
}
