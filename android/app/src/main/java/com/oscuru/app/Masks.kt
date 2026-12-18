package com.oscuru.app

import android.content.Context
import android.util.Log
import com.google.ai.edge.litert.Accelerator
import com.google.ai.edge.litert.CompiledModel
import com.google.ai.edge.litert.Environment
import com.google.ai.edge.litert.TensorBuffer
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors

/**
 * SAM 3.1 for the shared Swift's masks (OscuruAndroid/LiteRTMasks.swift), run by Google's LiteRT on
 * the phone's graphics chip where it can, on its processor otherwise. Swift decides what to ask and
 * what the answers mean (SAM3Finder, as on the iPhone); this only runs the models:
 *
 * - `read`: the picture (672 × 672, three planes of floats) through the image model, four files run
 *   one after the other, each handed the one before's output. What it makes of the picture is kept
 *   here, and Swift is told the number of the reading.
 * - `detect`: the detector on the kept reading, with a prompt (32 × 256 floats) and its 32 flags.
 * - `tap`: the tracker on the kept reading, with up to 64 points and their labels (1 in, 0 out).
 * - `letGo`: drops the models and the reading.
 *
 * The files come in the `masks` asset pack (Google Play installs it with the app; scripts/fetch-models.sh
 * fetches them for a build), as `sam31/<file>`; a file in `<files>/masks/sam31` is used first (a build
 * without the pack, files pushed by adb). Each call is answered from one thread of its own, never Android's
 * main thread, as Swift waits for it inside a render.
 */
object Masks {
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "Oscuru masks") }
    private lateinit var context: Context
    private var folder: File? = null
    private var environment: Environment? = null
    private val models = HashMap<String, CompiledModel>()
    /** What the image model made of the last picture read, by output name, and that reading's number. */
    private var features: Map<String, TensorBuffer>? = null
    private var reading = 0

    private const val PACKED = "sam31"
        private val FEATURES = listOf("d0", "d1", "d2", "t0", "t1", "t2")
    /**
     * The tracker's places for points: a file has a fixed number, and the places not used are labelled
     * -2, which the file leaves out of every attention, so the masks are those of the points given alone.
     */
    private const val POINTS = 64

    /**
     * Where Swift finds SAM 3.1 (`prompts.bin`, unpacked from the asset pack there): the folder, or
     * null when this build has no SAM 3.1. On a worker thread: it may copy a file.
     */
    fun prepare(context: Context): File? {
        this.context = context.applicationContext
        val folder = File(context.filesDir, "masks/$PACKED")
        val prompts = File(folder, "prompts.bin")
        if (!prompts.exists()) {
            try {
                folder.mkdirs()
                context.assets.open("$PACKED/prompts.bin").use { input -> prompts.outputStream().use { input.copyTo(it) } }
            } catch (e: java.io.IOException) {
                return null
            }
        }
        this.folder = folder
        return folder
    }

    fun call(id: Int, json: JSONObject, body: ByteArray?) = worker.execute {
        try {
            when (json.optString("step")) {
                "read" -> read(id, floats(body))
                "detect" -> detect(id, json, floats(body))
                "tap" -> tap(id, json, floats(body))
                "letGo" -> {
                    letGo()
                    reply(id, JSONObject())
                }
                else -> fail(id, "no step ${json.optString("step")}")
            }
        } catch (e: Throwable) {
            fail(id, "SAM 3.1 on LiteRT: ${e.message ?: e.javaClass.simpleName}")
        }
    }

    private fun reply(id: Int, json: JSONObject, body: ByteArray? = null) =
        Oscuru.reply(id, json.put("last", true).toString().toByteArray(), body)

    private fun fail(id: Int, message: String) = Oscuru.reply(id, JSONObject().put("error", message).toString().toByteArray(), null)

    /** Whether the graphics chip failed to take a model: the rest go to the processor straight away. */
    private var noGpu = false

    /**
     * A model, compiled once for the graphics chip (LiteRT puts what it cannot run there on the
     * processor); where the chip cannot take the model at all (no OpenCL and an OpenGL that fails, as
     * in the emulator), on the processor alone.
     */
    private fun model(name: String): CompiledModel = models.getOrPut(name) {
        val environment = environment ?: Environment.create(context).also { environment = it }
        val pushed = File(folder, "$name.tflite")
        fun compile(options: CompiledModel.Options) =
            if (pushed.exists()) CompiledModel.create(pushed.path, options, environment)
            else CompiledModel.create(context.assets, "$PACKED/$name.tflite", options, environment)
        val started = System.nanoTime()
        val gpu = CompiledModel.Options(Accelerator.GPU).apply {
            // The compiled programs are kept, so the next launch skips compiling them.
            gpuOptions = CompiledModel.GpuOptions(
                serializationDir = context.cacheDir.path, modelCacheKey = "sam31-$name", serializeProgramCache = true,
            )
        }
        val model = try {
            if (noGpu) null else compile(gpu)
        } catch (e: com.google.ai.edge.litert.LiteRtException) {
            Log.w("Oscuru", "Masks: the graphics chip cannot run $name (${e.message}); using the processor")
            noGpu = true
            null
        } ?: compile(CompiledModel.Options(Accelerator.CPU))
        val where = when {
            model.isNonCpuFullyAccelerated() -> "all on the graphics chip"
            noGpu -> "on the processor"
            else -> "partly on the processor"
        }
        Log.i("Oscuru", "Masks: $name ready in ${(System.nanoTime() - started) / 1_000_000} ms, $where")
        model
    }

    private fun read(id: Int, pixels: FloatArray) {
        val started = System.nanoTime()
        features?.values?.forEach { it.close() }
        features = null
        val first = model("image0")
        val input = first.createInputBuffers()
        input[0].writeFloat(pixels)
        var hidden = first.run(input)[0]
        input.forEach { it.close() }
        for (part in 1..2) {
            val model = model("image$part")
            val output = model.createOutputBuffers()[0]
            pass(model, hidden, output)
            hidden.close()
            hidden = output
        }
        val last = model("image3")
        val named = FEATURES.associateWith { last.createOutputBuffer(it) }
        pass(last, mapOf("h" to hidden), named)
        hidden.close()
        features = named
        reading += 1
        Log.i("Oscuru", "Masks: picture read in ${(System.nanoTime() - started) / 1_000_000} ms")
        reply(id, JSONObject().put("reading", reading))
    }

    private fun detect(id: Int, json: JSONObject, words: FloatArray) {
        val features = kept(json)
        val model = model("detect")
        val prompt = model.createInputBuffer("prompt").apply { writeFloat(words) }
        val valid = model.createInputBuffer("valid").apply { writeLong(json.getJSONArray("valid").longs(32, 0)) }
        val outputs = linkedMapOf(
            "scores" to intArrayOf(1, 200), "masks" to intArrayOf(1, 200, 192, 192), "semantic" to intArrayOf(1, 1, 192, 192),
        )
        val buffers = outputs.keys.associateWith { model.createOutputBuffer(it) }
        pass(model, mapOf("d0" to features.getValue("d0"), "d1" to features.getValue("d1"), "d2" to features.getValue("d2"), "prompt" to prompt, "valid" to valid), buffers)
        answer(id, outputs, buffers)
        prompt.close()
        valid.close()
    }

    private fun tap(id: Int, json: JSONObject, points: FloatArray) {
        val features = kept(json)
        val labels = json.getJSONArray("labels")
        if (labels.length() > POINTS) throw IllegalArgumentException("${labels.length()} points, at most $POINTS")
        val model = model("tap")
        // Places not used: label -2 (left out), at the origin.
        val placed = FloatArray(POINTS * 2).also { points.copyInto(it, 0, 0, minOf(points.size, it.size)) }
        val pointsBuffer = model.createInputBuffer("points").apply { writeFloat(placed) }
        val labelsBuffer = model.createInputBuffer("labels").apply { writeLong(labels.longs(POINTS, -2)) }
        val outputs = linkedMapOf("masks" to intArrayOf(1, 1, 3, 192, 192), "iou" to intArrayOf(1, 1, 3), "object" to intArrayOf(1, 1, 1))
        val buffers = outputs.keys.associateWith { model.createOutputBuffer(it) }
        pass(model, mapOf("t0" to features.getValue("t0"), "t1" to features.getValue("t1"), "t2" to features.getValue("t2"), "points" to pointsBuffer, "labels" to labelsBuffer), buffers)
        answer(id, outputs, buffers)
        pointsBuffer.close()
        labelsBuffer.close()
    }

    /** The features of the reading `json` names, if they are still the ones kept. */
    private fun kept(json: JSONObject): Map<String, TensorBuffer> {
        val features = features
        if (features == null || json.optInt("reading") != reading) throw IllegalStateException("the picture was read again since")
        return features
    }

    /**
     * Runs `model`, handing it another model's outputs as they are where LiteRT takes them (on the
     * graphics chip they stay there), and copied into its own input buffers where it does not.
     */
    private fun pass(model: CompiledModel, inputs: Map<String, TensorBuffer>, outputs: Map<String, TensorBuffer>) {
        try {
            model.run(inputs, outputs)
        } catch (e: com.google.ai.edge.litert.LiteRtException) {
            val copies = inputs.mapValues { (name, buffer) ->
                model.createInputBuffer(name).also { copy ->
                    val type = model.getInputTensorType(name).elementType
                    if (type == com.google.ai.edge.litert.TensorType.ElementType.INT64) copy.writeLong(buffer.readLong()) else copy.writeFloat(buffer.readFloat())
                }
            }
            try {
                model.run(copies, outputs)
            } finally {
                copies.values.forEach { it.close() }
            }
        }
    }

    /** `pass` for a part of the image model: one input, one output. */
    private fun pass(model: CompiledModel, input: TensorBuffer, output: TensorBuffer) {
        try {
            model.run(listOf(input), listOf(output))
        } catch (e: com.google.ai.edge.litert.LiteRtException) {
            model.createInputBuffers()[0].use { copy ->
                copy.writeFloat(input.readFloat())
                model.run(listOf(copy), listOf(output))
            }
        }
    }

    /** The outputs, their floats one after another (little-endian) with each one's name and shape as ONNX gives it. */
    private fun answer(id: Int, shapes: Map<String, IntArray>, buffers: Map<String, TensorBuffer>) {
        val values = shapes.keys.map { buffers.getValue(it).readFloat() }
        val bytes = ByteBuffer.allocate(values.sumOf { it.size } * 4).order(ByteOrder.LITTLE_ENDIAN)
        val view = bytes.asFloatBuffer()
        values.forEach { view.put(it) }
        val listed = JSONArray()
        shapes.forEach { (name, shape) -> listed.put(JSONObject().put("name", name).put("shape", JSONArray(shape.toList()))) }
        buffers.values.forEach { it.close() }
        reply(id, JSONObject().put("outputs", listed), bytes.array())
    }

    fun letGo() {
        features?.values?.forEach { it.close() }
        features = null
        models.values.forEach { it.close() }
        models.clear()
    }

    private fun floats(body: ByteArray?): FloatArray {
        val bytes = ByteBuffer.wrap(body ?: ByteArray(0)).order(ByteOrder.LITTLE_ENDIAN).asFloatBuffer()
        return FloatArray(bytes.remaining()).also { bytes.get(it) }
    }

    private fun JSONArray.longs(size: Int, padding: Long) = LongArray(size) { if (it < length()) getLong(it) else padding }
}
