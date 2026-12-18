package com.oscuru.app

import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.roundToInt

/** What DngCreator cannot write into its DNGs, added afterwards. */
object Dng {
    private const val BASELINE_EXPOSURE = 50730
    private const val SRATIONAL = 10

    /**
     * `dng` with BaselineExposure `ev` in its first IFD (the RAW image's, from DngCreator): that IFD
     * written again at the end with the tag added, and the header pointed at it. Everything else
     * stays where it was, so every offset in the file still holds.
     */
    fun withBaselineExposure(dng: ByteArray, ev: Double): ByteArray {
        val order = if (dng[0] == 'I'.code.toByte()) ByteOrder.LITTLE_ENDIAN else ByteOrder.BIG_ENDIAN
        val file = ByteBuffer.wrap(dng).order(order)
        val ifd = file.getInt(4)
        val count = file.getShort(ifd).toInt() and 0xffff
        val entries = (0 until count).map { dng.copyOfRange(ifd + 2 + 12 * it, ifd + 14 + 12 * it) }
        fun tag(entry: ByteArray) = ByteBuffer.wrap(entry).order(order).getShort(0).toInt() and 0xffff
        if (entries.any { tag(it) == BASELINE_EXPOSURE }) return dng
        val next = file.getInt(ifd + 2 + 12 * count)
        // The value (8 bytes, word-aligned), then the IFD.
        val valueAt = (dng.size + 1) / 2 * 2
        val newIFD = valueAt + 8
        val out = ByteBuffer.allocate(newIFD + 2 + 12 * (count + 1) + 4).order(order)
        out.put(dng)
        out.position(valueAt)
        out.putInt((ev * 1_000_000).roundToInt()).putInt(1_000_000)
        val added = ByteBuffer.allocate(12).order(order)
            .putShort(BASELINE_EXPOSURE.toShort()).putShort(SRATIONAL.toShort()).putInt(1).putInt(valueAt).array()
        out.putShort((count + 1).toShort())
        for (entry in (entries + listOf(added)).sortedBy { tag(it) }) out.put(entry)
        out.putInt(next)
        out.putInt(4, newIFD)
        return out.array()
    }
}
