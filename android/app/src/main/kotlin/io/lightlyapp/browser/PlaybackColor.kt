package io.lightlyapp.browser

import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.view.Display
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.ColorInfo
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.container.NalUnitUtil

internal enum class HdrMode(val label: Int) {
    AUTO(R.string.hdr_auto), NATIVE(R.string.hdr_native), SDR(R.string.hdr_sdr),
}

@OptIn(UnstableApi::class)
internal data class PlaybackColor(
    val mime: String?,
    val info: ColorInfo?,
    val hdr10Plus: Boolean = false,
) {
    val codec get() = when (mime) {
        MimeTypes.VIDEO_H265 -> "HEVC"
        MimeTypes.VIDEO_H264 -> "AVC"
        MimeTypes.VIDEO_DOLBY_VISION -> "Dolby Vision"
        else -> mime?.substringAfter('/')?.uppercase()
    }
    val gamut get() = when (info?.colorSpace) {
        C.COLOR_SPACE_BT2020 -> "BT.2020"
        C.COLOR_SPACE_BT709 -> "BT.709"
        C.COLOR_SPACE_BT601 -> "BT.601"
        else -> null
    }
    val dynamicRange get() = when {
        mime == MimeTypes.VIDEO_DOLBY_VISION -> "Dolby Vision"
        info?.colorTransfer == C.COLOR_TRANSFER_HLG -> "HLG"
        info?.colorTransfer == C.COLOR_TRANSFER_ST2084 -> when {
            hdr10Plus -> "HDR10+"
            info.colorSpace == C.COLOR_SPACE_BT2020 && (info.lumaBitdepth == 10 || info.hdrStaticInfo != null) -> "HDR10"
            else -> "HDR (PQ)"
        }
        info?.colorTransfer == C.COLOR_TRANSFER_SDR || info?.colorTransfer == C.COLOR_TRANSFER_SRGB ||
            info?.colorTransfer == C.COLOR_TRANSFER_GAMMA_2_2 -> "SDR"
        else -> null
    }

    // Wide gamut or 10-bit alone does not imply HDR. Dolby Vision can require its own mapping.
    val canMap get() = mime != MimeTypes.VIDEO_DOLBY_VISION &&
        info?.colorSpace == C.COLOR_SPACE_BT2020 && ColorInfo.isTransferHdr(info)

    fun supportsNative(types: IntArray): Boolean = when (info?.colorTransfer) {
        C.COLOR_TRANSFER_HLG -> Display.HdrCapabilities.HDR_TYPE_HLG in types
        C.COLOR_TRANSFER_ST2084 -> Display.HdrCapabilities.HDR_TYPE_HDR10 in types ||
            Display.HdrCapabilities.HDR_TYPE_HDR10_PLUS in types
        else -> false
    }
}

@Suppress("DEPRECATION")
internal fun Display.hdrTypes(): IntArray = if (Build.VERSION.SDK_INT >= 34) mode.supportedHdrTypes
    else hdrCapabilities.supportedHdrTypes

internal fun decoderLabel(name: String?): Int? {
    if (name.isNullOrBlank() || Build.VERSION.SDK_INT < 29) return null
    val codec = runCatching {
        MediaCodecList(MediaCodecList.ALL_CODECS).codecInfos.firstOrNull { it.name == name }
    }.getOrNull() ?: return null
    return when {
        codec.isHardwareAccelerated -> R.string.playback_hardware
        codec.isSoftwareOnly -> R.string.playback_software
        else -> null
    }
}

// Some MP4s carry the colour description only in the parameter set, without a colr box.
@OptIn(UnstableApi::class)
private fun MediaFormat.parameterSetColor(mime: String?): ColorInfo? {
    if (mime != MimeTypes.VIDEO_H265 && mime != MimeTypes.VIDEO_H264) return null
    val data = getByteBuffer("csd-0")?.duplicate() ?: return null
    if (data.remaining() !in 5..1_048_576) return null
    val bytes = ByteArray(data.remaining()).also { data.get(it) }
    val flags = BooleanArray(3)
    var start = 0
    while (start < bytes.size) {
        val offset = NalUnitUtil.findNalUnit(bytes, start, bytes.size, flags) + 3
        if (offset >= bytes.size) break
        val header = bytes[offset].toInt()
        if (mime == MimeTypes.VIDEO_H265 && (header shr 1 and 63) == 33) {
            val sps = NalUnitUtil.parseH265SpsNalUnit(bytes, offset, bytes.size, null)
            return ColorInfo.Builder().setColorSpace(sps.colorSpace).setColorRange(sps.colorRange)
                .setColorTransfer(sps.colorTransfer).setLumaBitdepth(8 + sps.bitDepthLumaMinus8)
                .setChromaBitdepth(8 + sps.bitDepthChromaMinus8).build()
        }
        if (mime == MimeTypes.VIDEO_H264 && (header and 31) == 7) {
            val sps = NalUnitUtil.parseSpsNalUnit(bytes, offset, bytes.size)
            return ColorInfo.Builder().setColorSpace(sps.colorSpace).setColorRange(sps.colorRange)
                .setColorTransfer(sps.colorTransfer).setLumaBitdepth(8 + sps.bitDepthLumaMinus8)
                .setChromaBitdepth(8 + sps.bitDepthChromaMinus8).build()
        }
        start = offset + 1
    }
    return null
}

@OptIn(UnstableApi::class)
internal fun MediaFormat.playbackColor(): PlaybackColor {
    val mime = getString(MediaFormat.KEY_MIME)
    val sps = runCatching { parameterSetColor(mime) }.getOrNull()
    val builder = sps?.buildUpon() ?: ColorInfo.Builder()
    fun value(key: String) = runCatching { getInteger(key) }.getOrNull()?.takeIf { it > 0 }
    value(MediaFormat.KEY_COLOR_STANDARD)?.let {
        builder.setColorSpace(if (it == MediaFormat.COLOR_STANDARD_BT601_NTSC) C.COLOR_SPACE_BT601 else it)
    }
    value(MediaFormat.KEY_COLOR_TRANSFER)?.let(builder::setColorTransfer)
    value(MediaFormat.KEY_COLOR_RANGE)?.let(builder::setColorRange)
    value("bit-depth")?.let(builder::setLumaBitdepth)
    getByteBuffer(MediaFormat.KEY_HDR_STATIC_INFO)?.duplicate()?.let { buffer ->
        if (buffer.remaining() == 25) builder.setHdrStaticInfo(ByteArray(25).also { buffer.get(it) })
    }
    return PlaybackColor(mime, builder.build(), Build.VERSION.SDK_INT >= 29 && containsKey(MediaFormat.KEY_HDR10_PLUS_INFO))
}
