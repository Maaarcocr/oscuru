package com.oscuru.app

import android.content.ContentValues
import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.ColorSpace
import android.graphics.ImageDecoder
import android.provider.MediaStore
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import kotlin.coroutines.resume
import kotlinx.coroutines.suspendCancellableCoroutine

/**
 * Oscuru's shared Swift (liboscuru.so): the application's screens, their state and their actions.
 * Kotlin only draws what the tree says and sends the actions the person takes, as the iPhone's
 * SwiftUI views do. Everything here runs on the main thread, which is also Swift's main actor.
 */
object Oscuru {
    init {
        System.loadLibrary("oscuru")
    }

    @JvmStatic private external fun start(root: String, resources: String, config: String)
    @JvmStatic external fun reply(id: Int, json: ByteArray, body: ByteArray?)
    @JvmStatic private external fun request(id: Int, json: ByteArray)
    @JvmStatic private external fun picture(id: Int, turn: String, edge: Double)
    /** Short of memory: photos kept only to open again faster are closed, and caches let go. */
    @JvmStatic external fun letGo()

    /** The tree of screens, from the application to the one in focus. */
    var tree by mutableStateOf<Screen?>(null)
        private set

    private var started = false
    private var next = 0
    private val answers = HashMap<Int, (JSONObject) -> Unit>()
    private val pictures = HashMap<Int, (Bitmap?) -> Unit>()
    private var refreshing = false
    private var refreshAgain = false
    private val main = Handler(Looper.getMainLooper())

    private lateinit var context: Context

    fun start(context: Context, root: java.io.File, resources: java.io.File, masks: java.io.File?) {
        if (started) return
        started = true
        this.context = context.applicationContext
        Host.start(context)
        RawCamera.start(context)
        val config = JSONObject()
            .put("fixtures", BuildConfig.FIXTURES)
            .put("app", "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})")
            .put("device", android.os.Build.MODEL)
            .put("system", "Android ${android.os.Build.VERSION.RELEASE}")
            .put("build", context.packageManager.getPackageInfo(context.packageName, 0).lastUpdateTime.toString())
            .apply { if (masks != null) put("masks", masks.path) }
        start(root.path, resources.path, config.toString())
    }

    /** One request of the driver's protocol: `{"ls": {}}`, `{"do": {"action": ..., "arguments": ...}}`. */
    suspend fun send(request: JSONObject): JSONObject = suspendCancellableCoroutine { done ->
        val id = next++
        if (BuildConfig.FIXTURES) Log.i("Oscuru", "Host: sent ${request.toString().take(60)}")
        answers[id] = { answer ->
            answer.optJSONObject("tree")?.let { tree = Screen(it) }
            done.resume(answer)
        }
        request(id, request.toString().toByteArray())
    }

    suspend fun act(action: String, arguments: JSONObject? = null): JSONObject =
        send(JSONObject().put("do", JSONObject().put("action", action).apply { if (arguments != null) put("arguments", arguments) }))

    /** The version a turn of the open photo's conversation made, `edge` pixels on its long side. */
    suspend fun picture(turn: String, edge: Double): Bitmap? = suspendCancellableCoroutine { done ->
        val id = next++
        if (BuildConfig.FIXTURES) Log.i("Oscuru", "Host: asked for a ${edge.toInt()} picture")
        pictures[id] = { done.resume(it) }
        picture(id, turn, edge)
    }

    // Called from Swift.

    @JvmStatic fun answered(id: Int, json: ByteArray) {
        answers.remove(id)?.invoke(JSONObject(String(json)))
        if (BuildConfig.FIXTURES) Log.i("Oscuru", "Host: read an answer of ${json.size} bytes")
    }

    /** Something on the screens changed: the tree is asked for again, at most one request at a time. */
    @JvmStatic fun changed() {
        if (refreshing) {
            refreshAgain = true
            return
        }
        refreshing = true
        val id = next++
        answers[id] = { answer ->
            answer.optJSONObject("tree")?.let { tree = Screen(it) }
            refreshing = false
            if (refreshAgain) {
                refreshAgain = false
                main.post { changed() }
            }
        }
        request(id, """{"ls": {}}""".toByteArray())
    }

    /** Runs `block` on the main thread, later. */
    fun onMain(block: () -> Unit) {
        main.post(block)
    }

    /** A call Swift waits on (Host.kt answers it). */
    @JvmStatic fun call(id: Int, json: ByteArray, body: ByteArray?) {
        val request = JSONObject(String(json))
        // Asked for inside a render, which may be waiting on the main thread's work: answered on a thread of its own.
        if (request.optString("call") == "masks") return Masks.call(id, request, body)
        // The camera answers from its own thread.
        if (request.optString("call") == "camera") return RawCamera.call(id, request, body).let {}
        if (Looper.myLooper() == Looper.getMainLooper()) Host.call(id, request, body) else main.post { Host.call(id, request, body) }
    }

    @JvmStatic fun pictured(id: Int, rgba: ByteArray?, width: Int, height: Int) {
        val bitmap = rgba?.let {
            Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).apply { copyPixelsFromBuffer(ByteBuffer.wrap(it)) }
        }
        pictures.remove(id)?.invoke(bitmap)
        if (BuildConfig.FIXTURES) Log.i("Oscuru", "Host: picture shown")
    }

    /** Android's own JPEG encoder, for the engine (thumbnails, what the assistant is shown). Any thread. */
    @JvmStatic fun jpeg(rgba: ByteArray, width: Int, height: Int, quality: Int): ByteArray {
        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
        bitmap.copyPixelsFromBuffer(ByteBuffer.wrap(rgba))
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.JPEG, quality, out)
        bitmap.recycle()
        return out.toByteArray()
    }

    /**
     * A JPEG, HEIC, PNG or WebP picture for the engine, decoded by Android in its own colour space and
     * drawn upright into extended linear sRGB half floats. `size` gets its width and height. Any thread.
     */
    @JvmStatic fun decode(path: String, size: IntArray): ByteArray? = try {
        val decoded = ImageDecoder.decodeBitmap(ImageDecoder.createSource(java.io.File(path))) { decoder, _, _ ->
            decoder.allocator = ImageDecoder.ALLOCATOR_SOFTWARE
        }
        val linear = Bitmap.createBitmap(
            decoded.width, decoded.height, Bitmap.Config.RGBA_F16, true, ColorSpace.get(ColorSpace.Named.LINEAR_EXTENDED_SRGB),
        )
        Canvas(linear).drawBitmap(decoded, 0f, 0f, null)
        decoded.recycle()
        val bytes = ByteBuffer.allocate(linear.byteCount)
        linear.copyPixelsToBuffer(bytes)
        size[0] = linear.width
        size[1] = linear.height
        linear.recycle()
        bytes.array()
    } catch (e: Exception) {
        null
    }

    /** Adds a file to the person's gallery, in Pictures/Oscuru. Any thread. */
    @JvmStatic fun save(path: String): Boolean {
        val file = java.io.File(path)
        val resolver = context.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, file.name)
            put(MediaStore.Images.Media.MIME_TYPE, mimeType(file))
            put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/Oscuru")
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), values) ?: return false
        resolver.openOutputStream(uri)?.use { out -> file.inputStream().use { it.copyTo(out) } } ?: return false
        values.clear()
        values.put(MediaStore.Images.Media.IS_PENDING, 0)
        resolver.update(uri, values, null, null)
        return true
    }

    fun mimeType(file: java.io.File): String = when (file.extension.lowercase()) {
        "jpg", "jpeg" -> "image/jpeg"
        "dng" -> "image/x-adobe-dng"
        "heic", "heif" -> "image/heic"
        "png" -> "image/png"
        else -> "application/octet-stream"
    }
}

/** A screen of the tree: its name, what it shows, the actions it takes now, and the screen in front of it. */
class Screen(json: JSONObject) {
    val name: String = json.getString("name")
    val state: JSONObject = json.optJSONObject("state") ?: JSONObject()
    val actions: List<String> = json.optJSONArray("actions").strings().map { it.substringBefore("(") }
    val child: Screen? = json.optJSONObject("child")?.let { Screen(it) }

    /** This screen and every one in front of it, the one in focus last. */
    val chain: List<Screen> get() = listOf(this) + (child?.chain ?: emptyList())
    fun find(name: String): Screen? = chain.firstOrNull { it.name == name }
    fun takes(action: String) = action in actions
}

fun JSONArray?.strings(): List<String> = if (this == null) emptyList() else (0 until length()).map { getString(it) }
fun JSONArray?.objects(): List<JSONObject> = if (this == null) emptyList() else (0 until length()).map { getJSONObject(it) }
