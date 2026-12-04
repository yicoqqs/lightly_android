package io.lightlyapp.browser

import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.NalUnitUtil
import androidx.media3.container.ParsableNalUnitBitArray
import java.nio.ByteBuffer

internal data class VideoPictureUnits(val frames: Int, val fields: Int)

/** Reads the AVC slice headers without changing the decoder's input buffer. */
@OptIn(UnstableApi::class)
internal class AvcPictureSamples(initializationData: List<ByteArray>) {
    private val sequenceSets = arrayOfNulls<NalUnitUtil.SpsData>(32)
    private val pictureSets = arrayOfNulls<NalUnitUtil.PpsData>(256)
    private val header = ByteArray(2048)
    private val bits = ParsableNalUnitBitArray(header, 0, 0)

    init {
        for (data in initializationData) {
            read(ByteBuffer.wrap(data), 0, data.size)
        }
    }

    fun read(buffer: ByteBuffer, offset: Int, size: Int): VideoPictureUnits? {
        if (offset < 0 || size <= 0 || size > buffer.limit() - offset) return null
        val end = offset + size
        var start = findStart(buffer, offset, end)
        if (start < 0) return null
        var frames = 0
        var fields = 0
        while (start + 3 < end) {
            val nal = start + 3
            val next = findStart(buffer, nal + 1, end)
            when (buffer.get(nal).toInt() and 0x1f) {
                NalUnitUtil.H264_NAL_UNIT_TYPE_SPS -> {
                    val count = copyHeader(buffer, nal, if (next < 0) end else next)
                    val data = runCatching { NalUnitUtil.parseSpsNalUnit(header, 0, count) }.getOrNull()
                    if (data != null && data.seqParameterSetId in sequenceSets.indices) {
                        sequenceSets[data.seqParameterSetId] = data
                    }
                }
                NalUnitUtil.H264_NAL_UNIT_TYPE_PPS -> {
                    val count = copyHeader(buffer, nal, if (next < 0) end else next)
                    val data = runCatching { NalUnitUtil.parsePpsNalUnit(header, 0, count) }.getOrNull()
                    if (data != null && data.picParameterSetId in pictureSets.indices) {
                        pictureSets[data.picParameterSetId] = data
                    }
                }
                NalUnitUtil.H264_NAL_UNIT_TYPE_NON_IDR,
                NalUnitUtil.H264_NAL_UNIT_TYPE_PARTITION_A,
                NalUnitUtil.H264_NAL_UNIT_TYPE_IDR -> {
                    val count = copyHeader(buffer, nal + 1, if (next < 0) end else next)
                    bits.reset(header, 0, count)
                    val firstBlock = readUnsigned() ?: return null
                    if (firstBlock == 0 || frames + fields == 0) {
                        val field = readFieldFlag() ?: return null
                        if (field) fields++ else frames++
                    }
                }
            }
            if (next < 0) break
            start = next
        }
        return VideoPictureUnits(frames, fields)
    }

    private fun readFieldFlag(): Boolean? {
        readUnsigned() ?: return null // slice_type
        val id = readUnsigned() ?: return null
        val pps = pictureSets.getOrNull(id) ?: return null
        val sps = sequenceSets.getOrNull(pps.seqParameterSetId) ?: return null
        if (sps.frameMbsOnlyFlag) return false
        val beforeFieldFlag = sps.frameNumLength + if (sps.separateColorPlaneFlag) 2 else 0
        if (!bits.canReadBits(beforeFieldFlag + 1)) return null
        bits.skipBits(beforeFieldFlag)
        return bits.readBit()
    }

    private fun readUnsigned(): Int? = if (bits.canReadExpGolombCodedNum()) bits.readUnsignedExpGolombCodedInt() else null

    private fun copyHeader(buffer: ByteBuffer, start: Int, end: Int): Int {
        val count = minOf(header.size, end - start)
        for (i in 0 until count) header[i] = buffer.get(start + i)
        return count
    }

    private fun findStart(buffer: ByteBuffer, from: Int, end: Int): Int {
        for (i in from + 2 until end) {
            if (buffer.get(i) == 1.toByte() && buffer.get(i - 1) == 0.toByte() && buffer.get(i - 2) == 0.toByte()) {
                return i - 2
            }
        }
        return -1
    }
}
