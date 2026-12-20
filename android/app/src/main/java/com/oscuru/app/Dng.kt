package com.oscuru.app

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.roundToInt

/** What DngCreator cannot write into its DNGs, added afterwards. */
object Dng {
    private const val BASELINE_EXPOSURE = 50730
    private const val SRATIONAL = 10

    /**
     * `dng` with `ev` more BaselineExposure in its first IFD (the RAW image's, from DngCreator): that IFD
     * written again at the end with the tag added, and the header pointed at it. Everything else
     * stays where it was, so every offset in the file still holds. `length`: how much of `dng` is the
     * file (a stream's buffer, read without copying it first).
     */
    fun withBaselineExposure(dng: ByteArray, ev: Double, length: Int = dng.size): ByteArray {
        val order = if (dng[0] == 'I'.code.toByte()) ByteOrder.LITTLE_ENDIAN else ByteOrder.BIG_ENDIAN
        val file = ByteBuffer.wrap(dng).order(order)
        val ifd = file.getInt(4)
        val count = file.getShort(ifd).toInt() and 0xffff
        val entries = (0 until count).map { dng.copyOfRange(ifd + 2 + 12 * it, ifd + 14 + 12 * it) }
        fun tag(entry: ByteArray) = ByteBuffer.wrap(entry).order(order).getShort(0).toInt() and 0xffff
        // DngCreator writes its own (a few hundredths of a stop): ours goes on top of it, in its place.
        val existing = entries.firstOrNull { tag(it) == BASELINE_EXPOSURE }?.let { entry ->
            val at = ByteBuffer.wrap(entry).order(order).getInt(8)
            val denominator = file.getInt(at + 4)
            if (denominator != 0) file.getInt(at).toDouble() / denominator else 0.0
        } ?: 0.0
        val total = ev + existing
        val kept = entries.filter { tag(it) != BASELINE_EXPOSURE }
        val next = file.getInt(ifd + 2 + 12 * count)
        // The value (8 bytes, word-aligned), then the IFD.
        val valueAt = (length + 1) / 2 * 2
        val newIFD = valueAt + 8
        val out = ByteBuffer.allocate(newIFD + 2 + 12 * (kept.size + 1) + 4).order(order)
        out.put(dng, 0, length)
        out.position(valueAt)
        out.putInt((total * 1_000_000).roundToInt()).putInt(1_000_000)
        val added = ByteBuffer.allocate(12).order(order)
            .putShort(BASELINE_EXPOSURE.toShort()).putShort(SRATIONAL.toShort()).putInt(1).putInt(valueAt).array()
        out.putShort((kept.size + 1).toShort())
        for (entry in (kept + listOf(added)).sortedBy { tag(it) }) out.put(entry)
        out.putInt(next)
        out.putInt(4, newIFD)
        return out.array()
    }

    /** A stream whose bytes can be read where they are. */
    class Stream(size: Int) : java.io.ByteArrayOutputStream(size) {
        val bytes: ByteArray get() = buf
        val length: Int get() = count
    }
}
