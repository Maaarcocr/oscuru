package com.oscuru.app

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.net.Uri
import android.provider.Settings
import android.util.Base64
import android.util.Size
import android.graphics.Matrix
import android.graphics.RectF
import android.graphics.SurfaceTexture
import android.view.Surface
import android.view.TextureView
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.systemBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Grid3x3
import androidx.compose.material.icons.filled.GridOff
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.BlendMode
import androidx.compose.ui.graphics.CompositingStrategy
import androidx.compose.ui.graphics.FilterQuality
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * The camera (OscuruFlow's `Camera`, run by RawCamera.kt): the viewfinder with its histogram and the
 * stripes on blown highlights, the line of values (aperture, time, ISO, focus, frames, compensation),
 * each a dial when chosen, the lenses, and the shutter. Everything comes from the screen's state.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun CameraScreen(camera: Screen, root: File) {
    val scope = rememberCoroutineScope()
    val state = camera.state
    val problem = state.optString("problem").takeIf { !state.isNull("problem") }
    LaunchedEffect(problem) { if (problem != null) android.util.Log.w("Oscuru", "Camera: problem $problem") }
    fun act(action: String, arguments: JSONObject? = null) {
        scope.launch { Oscuru.act(action, arguments) }
    }
    // Over the screens behind it: a tap anywhere on it is the camera's.
    Box(Modifier.fillMaxSize().background(Color.Black).pointerInput(Unit) { detectTapGestures { } }) {
        Column(Modifier.fillMaxSize().systemBarsPadding()) {
            Row(Modifier.fillMaxWidth().padding(horizontal = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                IconButton(onClick = { act("closeCamera") }) { Icon(Icons.Filled.Close, contentDescription = "Close", tint = Color.White) }
                Spacer(Modifier.weight(1f))
                state.optJSONArray("burst")?.let { burst ->
                    Text("${burst.getInt(0)} of ${burst.getInt(1)} · hold still", color = Color.White, style = MaterialTheme.typography.labelLarge)
                }
                Spacer(Modifier.weight(1f))
                val guides = state.optBoolean("guides")
                if (camera.takes("setGuides")) {
                    IconButton(onClick = { act("setGuides", JSONObject().put("shown", !guides)) }) {
                        Icon(if (guides) Icons.Filled.Grid3x3 else Icons.Filled.GridOff, contentDescription = "Guides", tint = Color.White)
                    }
                }
            }
            when (state.optString("status")) {
                "denied" -> Box(Modifier.weight(1f)) { Refused("Oscuru needs the camera to take photos. You can allow it in Settings.", settings = true) }
                "unavailable" -> Box(Modifier.weight(1f)) { Refused("No camera on this phone gives its RAW data to apps.", settings = false) }
                "starting" -> Box(Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.Center) { CircularProgressIndicator() }
                else -> {
                    // The viewfinder as large as what is left beside the controls lets it be.
                    Box(Modifier.fillMaxWidth().weight(1f), contentAlignment = Alignment.TopCenter) {
                        Viewfinder(camera, Modifier.aspectRatio(3f / 4f, matchHeightConstraintsFirst = true)) { x, y ->
                            act("focus", JSONObject().put("x", x).put("y", y))
                        }
                    }
                    Controls(camera, ::act)
                    // What went wrong with the last shot, until the next one.
                    state.optString("problem").takeIf { it.isNotEmpty() && !state.isNull("problem") }?.let { problem ->
                        val text = when {
                            problem == "noRAW" -> "This lens doesn't give its RAW data."
                            problem == "framesFailed" -> "The frames couldn't be merged; the photo is the first of them."
                            problem.startsWith("other(") -> problem.removePrefix("other(\"").removeSuffix("\")")
                            else -> "The photo couldn't be taken."
                        }
                        Text(text, color = MaterialTheme.colorScheme.error, modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp))
                    }
                }
            }
            Row(Modifier.fillMaxWidth().padding(24.dp), verticalAlignment = Alignment.CenterVertically) {
                Box(Modifier.weight(1f)) { LastShot(state, root) { act("openLastShot") } }
                val ready = camera.takes("shoot") && state.isNull("burst")
                Box(
                    Modifier.size(76.dp).border(4.dp, Color.White, CircleShape).padding(8.dp).clip(CircleShape)
                        .background(if (ready) Color.White else Color.Gray)
                        .clickable(enabled = ready) { act("shoot") },
                )
                Box(Modifier.weight(1f), contentAlignment = Alignment.CenterEnd) {
                    if (state.optInt("saving") > 0) CircularProgressIndicator(Modifier.size(28.dp), color = Color.White)
                }
            }
        }
    }
}

@Composable
private fun Refused(text: String, settings: Boolean) {
    val context = LocalContext.current
    Column(Modifier.fillMaxWidth().padding(32.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(16.dp)) {
        Text(text, color = Color.White, textAlign = TextAlign.Center)
        if (settings) {
            Button(onClick = {
                context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)))
            }) { Text("Open Settings") }
        }
    }
}

/** The live picture (a TextureView Camera2 draws into), the guides, the stripes and the histogram. */
@Composable
private fun Viewfinder(camera: Screen, modifier: Modifier, focus: (Double, Double) -> Unit) {
    val state = camera.state
    val size = RawCamera.previewSize
    var tapped by remember { mutableStateOf<Offset?>(null) }
    Box(modifier.clip(RoundedCornerShape(4.dp)).pointerInput(Unit) {
        detectTapGestures { offset ->
            tapped = offset
            focus(offset.x.toDouble() / this.size.width, offset.y.toDouble() / this.size.height)
        }
    }) {
        // A TextureView: Android turns the camera's frames upright in it, and the frames (the lens's
        // shape, on their side) fill a viewfinder of the same shape. A SurfaceView of the frames' own
        // size was stretched on Android 16.
        val texture = remember { mutableStateOf<Pair<TextureView, Surface>?>(null) }
        AndroidView(
            factory = { context ->
                TextureView(context).apply {
                    surfaceTextureListener = object : TextureView.SurfaceTextureListener {
                        override fun onSurfaceTextureAvailable(frames: SurfaceTexture, width: Int, height: Int) {
                            val size = RawCamera.previewSize
                            frames.setDefaultBufferSize(size.width, size.height)
                            val surface = Surface(frames)
                            texture.value = this@apply to surface
                            turn(this@apply, size)
                            RawCamera.viewfinder(surface, size)
                        }

                        override fun onSurfaceTextureSizeChanged(frames: SurfaceTexture, width: Int, height: Int) {
                            turn(this@apply, RawCamera.previewSize)
                        }

                        override fun onSurfaceTextureDestroyed(frames: SurfaceTexture): Boolean {
                            RawCamera.viewfinder(null, null)
                            texture.value?.second?.release()
                            texture.value = null
                            return true
                        }

                        override fun onSurfaceTextureUpdated(frames: SurfaceTexture) {}
                    }
                }
            },
            modifier = Modifier.fillMaxSize(),
        )
        // A lens of another shape: the frames take its size, and the session starts once they have.
        LaunchedEffect(size, texture.value) {
            val (view, surface) = texture.value ?: return@LaunchedEffect
            view.surfaceTexture?.setDefaultBufferSize(size.width, size.height)
            turn(view, size)
            RawCamera.viewfinder(surface, size)
        }
        Blown(state, Modifier.fillMaxSize())
        if (state.optBoolean("guides")) {
            Canvas(Modifier.fillMaxSize()) {
                val line = Color.White.copy(alpha = 0.45f)
                for (third in 1..2) {
                    drawLine(line, Offset(this.size.width * third / 3, 0f), Offset(this.size.width * third / 3, this.size.height), 1.5f)
                    drawLine(line, Offset(0f, this.size.height * third / 3), Offset(this.size.width, this.size.height * third / 3), 1.5f)
                }
            }
        }
        tapped?.let { point ->
            Canvas(Modifier.fillMaxSize()) {
                drawCircle(Color(0xFFFFD60A), radius = 36.dp.toPx(), center = point, style = androidx.compose.ui.graphics.drawscope.Stroke(1.5.dp.toPx()))
            }
        }
        Histogram(state, Modifier.align(Alignment.TopStart).padding(8.dp).size(96.dp, 44.dp))
    }
}

/** The histogram of the live frame, darkest on the left. */
@Composable
private fun Histogram(state: JSONObject, modifier: Modifier) {
    val bins = state.optJSONArray("histogram") ?: return
    Canvas(modifier.clip(RoundedCornerShape(6.dp)).background(Color.Black.copy(alpha = 0.45f)).padding(4.dp)) {
        val count = bins.length()
        if (count == 0) return@Canvas
        val peak = (0 until count).maxOf { bins.optDouble(it) }.takeIf { it > 0 } ?: return@Canvas
        val width = size.width / count
        for (index in 0 until count) {
            val height = (bins.optDouble(index) / peak).toFloat() * size.height
            drawRect(Color.White.copy(alpha = 0.85f), Offset(index * width, size.height - height), androidx.compose.ui.geometry.Size(width, height))
        }
    }
}

/** Stripes where the live frame is blown, the map turned upright as the viewfinder is. */
@Composable
private fun Blown(state: JSONObject, modifier: Modifier) {
    val encoded = state.optString("blown").takeIf { it.isNotEmpty() && !state.isNull("blown") } ?: return
    val width = state.optInt("blownWidth")
    val height = state.optInt("blownHeight")
    val rotation = state.optDouble("rotation", 90.0).toFloat()
    val image = remember(encoded, width, height, rotation) { stripes(Base64.decode(encoded, Base64.DEFAULT), width, height, rotation) } ?: return
    // Dark stripes, as on the iPhone: what is blown is bright, and the picture stays in view between them.
    Canvas(modifier.graphicsLayer(compositingStrategy = CompositingStrategy.Offscreen)) {
        drawImage(image, dstSize = IntSize(size.width.roundToInt(), size.height.roundToInt()), dstOffset = IntOffset.Zero, filterQuality = FilterQuality.None)
        val gap = 9.dp.toPx()
        var x = -size.height
        while (x < size.width) {
            drawLine(Color.Black.copy(alpha = 0.7f), Offset(x, size.height), Offset(x + size.height, 0f), 2.5.dp.toPx(), blendMode = BlendMode.SrcIn)
            x += gap
        }
    }
}

private fun stripes(blown: ByteArray, width: Int, height: Int, rotation: Float): ImageBitmap? {
    if (width <= 0 || height <= 0 || blown.size < width * height || blown.none { it != 0.toByte() }) return null
    val pixels = IntArray(width * height) { index ->
        if (blown[index] != 0.toByte()) -1 else 0
    }
    val map = Bitmap.createBitmap(pixels, width, height, Bitmap.Config.ARGB_8888)
    val turned = Bitmap.createBitmap(map, 0, 0, width, height, android.graphics.Matrix().apply { postRotate(rotation) }, false)
    return turned.asImageBitmap()
}

/** The line of values, the dial of the one chosen, and the lenses. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun Controls(camera: Screen, act: (String, JSONObject?) -> Unit) {
    val state = camera.state
    val values = state.optJSONObject("values") ?: JSONObject()
    val set = state.optJSONArray("set").strings()
    val settable = state.optJSONArray("settable").strings()
    val order = listOf("aperture", "time", "iso", "focus", "frames").filter { values.has(it) }
    val manual = state.optBoolean("manual")
    var chosen by remember { mutableStateOf<String?>(null) }
    LazyRow(Modifier.fillMaxWidth().padding(top = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp), contentPadding = androidx.compose.foundation.layout.PaddingValues(horizontal = 12.dp)) {
        items(order + "bias") { value ->
            val text = if (value == "bias") {
                if (manual) "Meter ${signed(state.optDouble("offset"))}" else "${signed(state.optDouble("bias"))} EV"
            } else {
                shown(value, values.optDouble(value), value in set)
            }
            FilterChip(
                selected = chosen == value,
                onClick = { chosen = if (chosen == value) null else value },
                enabled = value == "bias" && !manual || value in settable,
                label = { Text(text) },
            )
        }
    }
    when (val value = chosen) {
        null -> {}
        "bias" -> if (!manual) {
            Dial(listOf(-3.0, 3.0), state.optDouble("bias"), continuous = true, auto = null) { act("setBias", JSONObject().put("bias", (it * 3).roundToInt() / 3.0)) }
        }
        else -> {
            val stops = state.optJSONObject("stops")?.optJSONArray(value).let { array -> (0 until (array?.length() ?: 0)).map { array!!.getDouble(it) } }
            Dial(
                if (value == "focus") listOf(0.0, 1.0) else stops, values.optDouble(value), continuous = value == "focus",
                auto = if (value in set) ({ act("set", JSONObject().put("value", value).put("amount", JSONObject.NULL)) }) else null,
            ) { act("set", JSONObject().put("value", value).put("amount", it)) }
            if (value == "frames" && values.optDouble("frames") > 1) {
                Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton(onClick = { act("nextBracket", null) }) { Text("Bracket") }
                    TextButton(onClick = { act("nextInterval", null) }) { Text("Spacing") }
                }
            }
        }
    }
    val lenses = state.optJSONArray("lenses").objects()
    if (lenses.size > 1) {
        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth().padding(start = 48.dp, end = 48.dp, top = 12.dp)) {
            lenses.forEachIndexed { index, lens ->
                SegmentedButton(
                    selected = lens.getString("id") == state.optString("lens"),
                    onClick = { act("setZoom", JSONObject().put("zoom", lens.getDouble("zoom"))) },
                    shape = SegmentedButtonDefaults.itemShape(index, lenses.size),
                    label = { Text("${lens.getString("label")}×") },
                )
            }
        }
    }
}

/** A dial: the value's stops (or a smooth range), and Auto to hand it back to the camera. */
@Composable
private fun Dial(stops: List<Double>, value: Double, continuous: Boolean, auto: (() -> Unit)?, change: (Double) -> Unit) {
    if (stops.isEmpty()) return
    Row(Modifier.fillMaxWidth().padding(horizontal = 12.dp), verticalAlignment = Alignment.CenterVertically) {
        if (continuous) {
            var position by remember(value) { mutableFloatStateOf(value.toFloat()) }
            Slider(
                value = position, onValueChange = { position = it; change(it.toDouble()) },
                valueRange = stops.first().toFloat()..stops.last().toFloat(), modifier = Modifier.weight(1f),
            )
        } else {
            val nearest = stops.indices.minByOrNull { abs(stops[it] - value) } ?: 0
            var index by remember(nearest, stops.size) { mutableFloatStateOf(nearest.toFloat()) }
            Slider(
                value = index,
                onValueChange = {
                    index = it
                    change(stops[it.roundToInt().coerceIn(stops.indices)])
                },
                valueRange = 0f..(stops.size - 1).coerceAtLeast(1).toFloat(), steps = (stops.size - 2).coerceAtLeast(0), modifier = Modifier.weight(1f),
            )
        }
        if (auto != null) TextButton(onClick = auto) { Text("Auto") }
    }
}

private fun signed(value: Double): String = when {
    abs(value) < 0.05 -> "±0"
    value > 0 -> "+${"%.1f".format(value)}"
    else -> "%.1f".format(value)
}

/** A value as a camera writes it. */
private fun shown(value: String, amount: Double, set: Boolean): String = when (value) {
    "aperture" -> "ƒ${"%.1f".format(amount)}"
    "time" -> if (amount >= 0.3) "${if (amount == amount.toInt().toDouble()) amount.toInt().toString() else "%.1f".format(amount)}s" else "1/${(1 / amount).roundToInt()}"
    "iso" -> "ISO ${amount.roundToInt()}"
    "focus" -> if (set) "MF ${(amount * 100).roundToInt()}" else "AF"
    "frames" -> "×${amount.roundToInt()}"
    else -> "$amount"
}

/** The last photo this camera took, to open it. */
@Composable
private fun LastShot(state: JSONObject, root: File, open: () -> Unit) {
    val id = state.optString("lastPhoto").takeIf { it.isNotEmpty() && !state.isNull("lastPhoto") } ?: return
    val file = File(root, "library/photos/$id/thumb.jpg")
    var image by remember(id) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(id, state.optInt("saving")) {
        image = withContext(Dispatchers.IO) { BitmapFactory.decodeFile(file.path)?.asImageBitmap() }
    }
    Box(Modifier.size(56.dp).clip(RoundedCornerShape(8.dp)).background(Color.DarkGray).clickable(onClick = open)) {
        image?.let { Image(it, contentDescription = "Last photo", contentScale = ContentScale.Crop, modifier = Modifier.fillMaxSize()) }
    }
}

/**
 * With the phone on its side, the frames are turned to the screen as it is (Android turns them
 * upright for the phone held upright only); upright, nothing is needed.
 */
private fun turn(view: TextureView, size: Size) {
    val width = view.width.toFloat()
    val height = view.height.toFloat()
    if (width == 0f || height == 0f) return
    val rotation = view.display?.rotation ?: Surface.ROTATION_0
    val matrix = Matrix()
    val cx = width / 2
    val cy = height / 2
    if (rotation == Surface.ROTATION_90 || rotation == Surface.ROTATION_270) {
        val frames = RectF(0f, 0f, size.height.toFloat(), size.width.toFloat())
        val screen = RectF(0f, 0f, width, height)
        frames.offset(cx - frames.centerX(), cy - frames.centerY())
        matrix.setRectToRect(screen, frames, Matrix.ScaleToFit.FILL)
        val scale = maxOf(height / size.height, width / size.width)
        matrix.postScale(scale, scale, cx, cy)
        matrix.postRotate(90f * (rotation - 2), cx, cy)
    } else if (rotation == Surface.ROTATION_180) {
        matrix.postRotate(180f, cx, cy)
    }
    view.setTransform(matrix)
}
