package com.oscuru.app

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.ImageFormat
import android.graphics.Rect
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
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
import android.util.Log
import android.util.Size
import android.view.OrientationEventListener
import android.view.Surface
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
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
 * DngCreator (with the lens's shading map, which the engine applies).
 *
 * Lenses: each back camera that gives RAW. A logical camera (one made of several, as on Pixels)
 * stands for its own main lens, and each of its other lenses that gives RAW is offered by itself,
 * its frames asked of that lens alone.
 *
 * Calls (`"call": "camera"`), each answered on the camera's own thread:
 * `access`, `configure`, `observe` (stays open: readings and live frames for the instruments),
 * `start`, `stop`, `use`, `focusAt`, `focus`, `bias`, `apply`, `capture`, `burst`.
 */
object RawCamera {
    private lateinit var context: Context
    private val thread = HandlerThread("Oscuru camera").apply { start() }
    private val handler = Handler(thread.looper)
    private val executor = Executor { handler.post(it) }
    /** The instruments' frames are measured on a thread of their own, so the camera never waits for them. */
    private val meterHandler = Handler(HandlerThread("Oscuru camera meter").apply { start() }.looper)
    private val manager by lazy { context.getSystemService(CameraManager::class.java) }

    /** Asks for camera access over the activity; answers with whether it was given. Set by MainActivity. */
    var ask: ((Boolean) -> Unit) -> Unit = { it(false) }

    class Lens(
        val id: String, val camera: String, val physical: String?, val zoom: Double,
        val characteristics: CameraCharacteristics,
    ) {
        val label: String get() = (if (zoom < 0.8) 0.5 else (zoom * 2).roundToInt() / 2.0).let { if (it == it.toInt().toDouble()) "${it.toInt()}" else "$it" }
        val sensor: Rect get() = characteristics.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE)!!
        val rawSize: Size get() = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
            .getOutputSizes(ImageFormat.RAW_SENSOR).maxBy { it.width.toLong() * it.height }
        val orientation: Int get() = characteristics.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
        val nearest: Float get() = characteristics.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f
        val times: ClosedFloatingPointRange<Double> get() =
            characteristics.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)?.let { it.lower / 1e9..it.upper / 1e9 } ?: (1.0 / 8000)..1.0
        val isos: ClosedFloatingPointRange<Double> get() =
            characteristics.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)?.let { it.lower.toDouble()..it.upper.toDouble() } ?: 50.0..3200.0
        /** The shortest time a frame can take with the RAW stream running (a time set shorter still takes this long). */
        val shortestFrame: Long get() = characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
            .getOutputMinFrameDuration(ImageFormat.RAW_SENSOR, rawSize)
        val apertures: FloatArray get() = characteristics.get(CameraCharacteristics.LENS_INFO_AVAILABLE_APERTURES) ?: floatArrayOf(1.8f)
    }

    private var lenses = listOf<Lens>()
    private var lens: Lens? = null
    private var device: CameraDevice? = null
    private var opening = false
    private var session: CameraCaptureSession? = null
    private var raw: ImageReader? = null
    private var meter: ImageReader? = null
    private var running = false

    /** The viewfinder's surface, and the size it is to be given (the lens's frame, as wide as the screen takes). */
    private var surface: Surface? = null
    var previewSize by mutableStateOf(Size(1440, 1080))
        private set
    /** Goes up each time the session changes, for the viewfinder. */
    var sessions by mutableStateOf(0)
        private set

    // What the person set: nil is the camera's.
    @Volatile private var time: Long? = null
    @Volatile private var iso: Int? = null
    private var bias = 0.0
    /** A focus set by hand, as a lens position (0 nearest, 1 farthest). */
    private var focus: Double? = null
    /** Where the person last tapped, as the sensor's rectangle to focus and meter on. */
    private var region: MeteringRectangle? = null
    /** What the camera is doing now, from the latest frame. */
    private var last: CaptureResult? = null
    @Volatile private var observer: Int? = null
    private var lastReading = 0L
    private var lastStatistics = 0L
    /** The way the phone is held, in degrees clockwise from upright, for the shot's orientation. */
    @Volatile private var held = 0
    private var orientations: OrientationEventListener? = null

    private fun reply(id: Int, json: JSONObject, body: ByteArray? = null) = Oscuru.reply(id, json.toString().toByteArray(), body)
    private fun last(id: Int, json: JSONObject = JSONObject(), body: ByteArray? = null) = reply(id, json.put("last", true), body)
    private fun fail(id: Int, message: String) = reply(id, JSONObject().put("error", message))

    /** A call from Swift, from any thread. */
    fun call(id: Int, json: JSONObject, body: ByteArray?) = handler.post {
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
        Oscuru.onMain { ask { allowed -> handler.post { last(id, JSONObject().put("allowed", allowed)) } } }
    }

    private fun gives(characteristics: CameraCharacteristics) =
        characteristics.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)?.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_RAW) == true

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
            if (characteristics.get(CameraCharacteristics.LENS_FACING) != CameraMetadata.LENS_FACING_BACK || !gives(characteristics)) continue
            if (main == null) main = characteristics
            found += camera to null
            val logical = characteristics.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES)
                ?.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_LOGICAL_MULTI_CAMERA) == true
            if (!logical) continue
            // Its other lenses, each by itself: not the one the logical camera already is at 1×.
            val own = fullFrame(characteristics)
            for (physical in characteristics.physicalCameraIds) {
                val each = manager.getCameraCharacteristics(physical)
                if (!gives(each) || abs(fullFrame(each) / own - 1) < 0.08) continue
                found += camera to physical
            }
        }
        val reference = main?.let { fullFrame(it) }?.takeIf { it > 0 } ?: return emptyList()
        return found.map { (camera, physical) ->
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
        last(id, json)
    }

    private fun limits(lens: Lens) = JSONObject()
        .put("apertures", JSONArray(lens.apertures.map { it.toDouble() }))
        .put("times", JSONArray(listOf(lens.times.start, lens.times.endInclusive)))
        .put("isos", JSONArray(listOf(lens.isos.start, lens.isos.endInclusive)))
        .put("focus", lens.nearest > 0)

    private fun use(id: Int, lensID: String) {
        val next = lenses.firstOrNull { it.id == lensID } ?: return fail(id, "no lens $lensID")
        val changed = next !== lens
        lens = next
        // What was set stays set, as far as this lens goes; focus goes back to the camera.
        time = time?.let { it.coerceIn((next.times.start * 1e9).toLong(), (next.times.endInclusive * 1e9).toLong()) }
        iso = iso?.let { it.coerceIn(next.isos.start.toInt(), next.isos.endInclusive.toInt()) }
        focus = null
        region = null
        if (changed) {
            close()
            open()
        }
        last(id, JSONObject().put("limits", limits(next)).put("exposure", exposure()))
    }

    private fun exposure() = JSONObject().apply {
        time?.let { put("time", it / 1e9) }
        iso?.let { put("iso", it) }
    }

    // MARK: The session

    /** The viewfinder's surface is there at `size` (or gone). From the main thread. */
    fun viewfinder(surface: Surface?, size: Size?) = handler.post {
        this.surface = surface
        surfaceSize = size
        if (surface == null) close() else open()
    }

    private var surfaceSize: Size? = null
    /** The viewfinder's size for the lens in use: its frame's shape, no bigger than the screen needs. */
    private var wanted: Size? = null
    /** What the session running was made for. */
    private var made: Pair<Lens, Surface>? = null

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

    private fun open() {
        val lens = lens ?: return
        if (!running || surface == null || opening) return
        val map = lens.characteristics.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
        val aspect = lens.rawSize.width.toDouble() / lens.rawSize.height
        val preview = map.getOutputSizes(android.graphics.SurfaceTexture::class.java)
            .filter { abs(it.width.toDouble() / it.height - aspect) < 0.02 && it.width <= 1920 }
            .maxByOrNull { it.width.toLong() * it.height } ?: Size(1440, 1080)
        if (preview != wanted) {
            wanted = preview
            Oscuru.onMain { previewSize = preview }
        }
        if (device != null && device?.id == lens.camera) return createSession()
        device?.close()
        device = null
        opening = true
        try {
            manager.openCamera(lens.camera, executor, object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    opening = false
                    device = camera
                    if (!running) return close()
                    createSession()
                }

                override fun onDisconnected(camera: CameraDevice) {
                    opening = false
                    camera.close()
                    if (device === camera) device = null
                }

                override fun onError(camera: CameraDevice, error: Int) {
                    opening = false
                    Log.w("Oscuru", "Camera: error $error opening ${camera.id}")
                    camera.close()
                    if (device === camera) device = null
                }
            })
        } catch (e: SecurityException) {
            opening = false
            Log.w("Oscuru", "Camera: no access", e)
        }
    }

    private fun createSession() {
        val device = device ?: return
        val lens = lens ?: return
        val surface = surface ?: return
        // The viewfinder takes its size first (MainActivity's SurfaceView); then this runs again.
        if (surfaceSize != wanted) return
        if (session != null && made?.first === lens && made?.second === surface) return
        made = lens to surface
        session?.close()
        session = null
        raw?.close()
        meter?.close()
        val rawSize = lens.rawSize
        raw = ImageReader.newInstance(rawSize.width, rawSize.height, ImageFormat.RAW_SENSOR, 4)
        // The instruments' frames: small, the lens's shape.
        meter = ImageReader.newInstance(320, (320.0 * rawSize.height / rawSize.width).roundToInt() / 2 * 2, ImageFormat.YUV_420_888, 3).apply {
            setOnImageAvailableListener({ reader ->
                // A reader closed meanwhile (the lens changed): that frame is simply not measured.
                try {
                    reader.acquireLatestImage()?.use { measure(it) }
                } catch (e: IllegalStateException) {
                }
            }, meterHandler)
        }
        fun output(surface: Surface) = OutputConfiguration(surface).apply { lens.physical?.let { setPhysicalCameraId(it) } }
        val outputs = listOf(output(surface), output(meter!!.surface), output(raw!!.surface))
        val configuration = SessionConfiguration(SessionConfiguration.SESSION_REGULAR, outputs, executor, object : CameraCaptureSession.StateCallback() {
            override fun onConfigured(configured: CameraCaptureSession) {
                if (this@RawCamera.device !== device) return configured.close()
                session = configured
                Oscuru.onMain { sessions += 1 }
                repeat()
            }

            override fun onConfigureFailed(failed: CameraCaptureSession) {
                Log.w("Oscuru", "Camera: ${lens.id} cannot give RAW with a viewfinder")
            }
        })
        device.createCaptureSession(configuration)
    }

    private fun close() {
        made = null
        session?.close()
        session = null
        device?.close()
        device = null
        raw?.close()
        raw = null
        meter?.close()
        meter = null
    }

    /** A request for this lens, with what the person set. */
    private fun request(template: Int): CaptureRequest.Builder {
        val device = device!!
        val lens = lens!!
        val builder = if (lens.physical != null) device.createCaptureRequest(template, setOf(lens.physical)) else device.createCaptureRequest(template)
        val physicalKeys = lens.physical?.let { manager.getCameraCharacteristics(lens.camera).availablePhysicalCameraRequestKeys } ?: emptyList()
        fun <T> set(key: CaptureRequest.Key<T>, value: T) {
            builder.set(key, value)
            if (lens.physical != null && key in physicalKeys) builder.setPhysicalCameraKey(key, value, lens.physical)
        }
        val shown = last
        if (time != null || iso != null) {
            // Camera2 cannot leave one to the camera beside the other: what isn't set holds where it was.
            set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF)
            val exposure = time ?: shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L
            set(CaptureRequest.SENSOR_EXPOSURE_TIME, exposure)
            set(CaptureRequest.SENSOR_SENSITIVITY, iso ?: shown?.get(CaptureResult.SENSOR_SENSITIVITY) ?: 100)
            set(CaptureRequest.SENSOR_FRAME_DURATION, max(exposure, lens.shortestFrame))
        } else {
            set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_ON)
            val step = lens.characteristics.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP)?.toDouble() ?: (1.0 / 3)
            val range = lens.characteristics.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE)
            val steps = (bias / step).roundToInt().let { if (range != null) it.coerceIn(range.lower, range.upper) else it }
            set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, steps)
            region?.let { set(CaptureRequest.CONTROL_AE_REGIONS, arrayOf(it)) }
        }
        val position = focus
        if (position != null && lens.nearest > 0) {
            set(CaptureRequest.CONTROL_AF_MODE, CameraMetadata.CONTROL_AF_MODE_OFF)
            set(CaptureRequest.LENS_FOCUS_DISTANCE, (lens.nearest * (1 - position)).toFloat())
        } else if (lens.nearest > 0) {
            val modes = lens.characteristics.get(CameraCharacteristics.CONTROL_AF_AVAILABLE_MODES) ?: intArrayOf()
            val mode = if (region != null && CameraMetadata.CONTROL_AF_MODE_AUTO in modes) CameraMetadata.CONTROL_AF_MODE_AUTO
                else if (CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE in modes) CameraMetadata.CONTROL_AF_MODE_CONTINUOUS_PICTURE
                else CameraMetadata.CONTROL_AF_MODE_AUTO
            set(CaptureRequest.CONTROL_AF_MODE, mode)
            region?.let { set(CaptureRequest.CONTROL_AF_REGIONS, arrayOf(it)) }
        }
        return builder
    }

    private val watching = object : CameraCaptureSession.CaptureCallback() {
        override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, result: TotalCaptureResult) {
            val physical = lens?.physical
            last = physical?.let { result.physicalCameraResults[it] } ?: result
            read()
        }
    }

    /** The viewfinder's frames, with what is set now. */
    private fun repeat() {
        val session = session ?: return
        val surface = surface ?: return
        val builder = request(CameraDevice.TEMPLATE_PREVIEW)
        builder.addTarget(surface)
        meter?.let { builder.addTarget(it.surface) }
        try {
            session.setRepeatingRequest(builder.build(), watching, handler)
        } catch (e: Exception) {
            Log.w("Oscuru", "Camera: the viewfinder stopped", e)
        }
    }

    /** Focuses and meters on a point of the viewfinder (0…1 across and down, the phone upright). */
    private fun focusAt(x: Double, y: Double) {
        val lens = lens ?: return
        val session = session ?: return
        focus = null
        // The sensor lies on its side: turned back by its orientation.
        val (u, v) = when (lens.orientation) {
            90 -> y to 1 - x
            180 -> 1 - x to 1 - y
            270 -> 1 - y to x
            else -> x to y
        }
        val area = lens.sensor
        val half = (min(area.width(), area.height()) * 0.08).roundToInt()
        val cx = area.left + (u * area.width()).roundToInt()
        val cy = area.top + (v * area.height()).roundToInt()
        region = MeteringRectangle(
            Rect(max(area.left, cx - half), max(area.top, cy - half), min(area.right - 1, cx + half), min(area.bottom - 1, cy + half)),
            MeteringRectangle.METERING_WEIGHT_MAX - 1,
        )
        repeat()
        if (lens.nearest > 0) {
            val trigger = request(CameraDevice.TEMPLATE_PREVIEW)
            surface?.let { trigger.addTarget(it) }
            trigger.set(CaptureRequest.CONTROL_AF_TRIGGER, CameraMetadata.CONTROL_AF_TRIGGER_START)
            try {
                session.capture(trigger.build(), watching, handler)
            } catch (e: Exception) {
                Log.w("Oscuru", "Camera: could not focus", e)
            }
        }
    }

    /** Applies what Swift says is set: a time or an ISO set holds the other where it is. */
    private fun apply(id: Int, json: JSONObject) {
        val lens = lens ?: return fail(id, "no lens")
        val wantsTime = if (json.isNull("time") || !json.has("time")) null else json.getDouble("time")
        val wantsISO = if (json.isNull("iso") || !json.has("iso")) null else json.getDouble("iso")
        val holding = json.optBoolean("holding")
        val shown = last
        if (wantsTime == null && wantsISO == null) {
            time = null
            iso = null
        } else {
            time = ((wantsTime ?: if (holding) (shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) / 1e9 else null)
                ?: (shown?.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 16_666_666L) / 1e9)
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
        val now = System.nanoTime()
        if (now - lastReading < 120_000_000L) return
        lastReading = now
        val lens = lens ?: return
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

    /** A live frame, for the histogram and the blown-highlight marks: its luma and its chroma planes. */
    private fun measure(image: Image) {
        val now = System.nanoTime()
        if (now - lastStatistics < 120_000_000L) return
        lastStatistics = now
        val id = observer ?: return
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
        if (time != null || iso != null) {
            var sum = 0.0
            var count = 0
            for (y in 0 until height step 8) for (x in 0 until width step 8) {
                val level = (lumaBytes[y * lumaRow + x].toInt() and 0xff) / 255.0
                sum += if (level <= 0.04045) level / 12.92 else ((level + 0.055) / 1.055).pow(2.4)
                count++
            }
            offset = (ln(max(sum / count, 1e-4) / 0.18) / ln(2.0) * 10).roundToInt() / 10.0
        } else {
            offset = 0.0
        }
        val json = JSONObject().put("statistics", JSONObject()
            .put("width", width).put("height", height).put("lumaRow", lumaRow).put("chromaRow", width)
            .put("lumaBytes", lumaBytes.size))
        reply(id, json, lumaBytes + chromaBytes)
    }

    // MARK: Shots

    /** The way up the shot is, for its file: the sensor's orientation and how the phone was held. */
    private fun exifOrientation(lens: Lens): Int = when ((lens.orientation + held) % 360) {
        // EXIF's numbers: 6 turned 90°, 3 turned 180°, 8 turned 270°, 1 upright.
        90 -> 6
        180 -> 3
        270 -> 8
        else -> 1
    }

    /** One RAW frame at `exposure` (or what is set), as a DNG; `started` once the shutter has closed. */
    private fun shoot(exposure: Pair<Long, Int>?, started: () -> Unit, done: (Result<Triple<ByteArray, Long, Int>>) -> Unit) {
        val session = session ?: return done(Result.failure(IllegalStateException("The camera isn't running")))
        val lens = lens!!
        val reader = raw!!
        val builder = request(CameraDevice.TEMPLATE_STILL_CAPTURE)
        builder.addTarget(reader.surface)
        surface?.let { builder.addTarget(it) }
        if (exposure != null) {
            builder.set(CaptureRequest.CONTROL_AE_MODE, CameraMetadata.CONTROL_AE_MODE_OFF)
            builder.set(CaptureRequest.SENSOR_EXPOSURE_TIME, exposure.first)
            builder.set(CaptureRequest.SENSOR_SENSITIVITY, exposure.second)
            builder.set(CaptureRequest.SENSOR_FRAME_DURATION, max(exposure.first, lens.shortestFrame))
            lens.physical?.let {
                builder.setPhysicalCameraKey(CaptureRequest.SENSOR_EXPOSURE_TIME, exposure.first, it)
                builder.setPhysicalCameraKey(CaptureRequest.SENSOR_SENSITIVITY, exposure.second, it)
            }
        }
        // The lens's shading, written into the DNG for the engine to correct.
        builder.set(CaptureRequest.STATISTICS_LENS_SHADING_MAP_MODE, CameraMetadata.STATISTICS_LENS_SHADING_MAP_MODE_ON)
        val orientation = exifOrientation(lens)
        var result: CaptureResult? = null
        var image: Image? = null
        var finished = false
        fun write() {
            val shot = image ?: return
            val metadata = result ?: return
            if (finished) return
            Log.i("Oscuru", "Camera: shot ${shot.width}×${shot.height} at ${metadata.get(CaptureResult.SENSOR_EXPOSURE_TIME)} ns, ISO ${metadata.get(CaptureResult.SENSOR_SENSITIVITY)}")
            finished = true
            reader.setOnImageAvailableListener(null, null)
            try {
                val out = ByteArrayOutputStream(shot.width * shot.height * 2 + 65536)
                DngCreator(lens.characteristics, metadata).use { creator ->
                    creator.setOrientation(orientation)
                    creator.writeImage(out, shot)
                }
                done(Result.success(Triple(out.toByteArray(), metadata.get(CaptureResult.SENSOR_EXPOSURE_TIME) ?: 0L, metadata.get(CaptureResult.SENSOR_SENSITIVITY) ?: 0)))
            } catch (e: Exception) {
                Log.w("Oscuru", "Camera: could not write the DNG", e)
                done(Result.failure(e))
            } finally {
                shot.close()
            }
        }
        reader.setOnImageAvailableListener({ it.acquireNextImage()?.let { taken -> image?.close(); image = taken; write() } }, handler)
        session.capture(builder.build(), object : CameraCaptureSession.CaptureCallback() {
            override fun onCaptureStarted(session: CameraCaptureSession, request: CaptureRequest, timestamp: Long, frameNumber: Long) = started()

            override fun onCaptureCompleted(session: CameraCaptureSession, request: CaptureRequest, total: TotalCaptureResult) {
                result = lens.physical?.let { total.physicalCameraResults[it] } ?: total
                write()
            }

            override fun onCaptureFailed(session: CameraCaptureSession, request: CaptureRequest, failure: android.hardware.camera2.CaptureFailure) {
                if (finished) return
                finished = true
                reader.setOnImageAvailableListener(null, null)
                image?.close()
                done(Result.failure(IllegalStateException("The camera dropped the shot")))
            }
        }, handler)
    }

    private fun capture(id: Int) {
        shoot(null, { reply(id, JSONObject().put("shutter", true)) }) { result ->
            result.fold({ last(id, JSONObject(), it.first) }, {
                Log.w("Oscuru", "Camera: the shot failed", it)
                fail(id, it.message ?: "The shot failed")
            })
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
        fun next(index: Int) {
            if (index == count) return last(id)
            val at = (System.nanoTime() - started) / 1e9
            shoot(exposure(index), {}) { result ->
                result.fold({ (data, time, sensitivity) ->
                    val frame = exposure(index)
                    reply(id, JSONObject().put("frame", index + 1).put("at", at)
                        .put("time", if (time > 0) time / 1e9 else frame.first / 1e9)
                        .put("iso", if (sensitivity > 0) sensitivity.toDouble() else frame.second.toDouble()), data)
                    if (interval > 0) handler.postDelayed({ next(index + 1) }, (interval * 1000).toLong()) else next(index + 1)
                }, {
                    // What was taken before something went wrong is still a picture.
                    if (index == 0) fail(id, it.message ?: "The shot failed") else last(id)
                })
            }
        }
        next(0)
    }
}
