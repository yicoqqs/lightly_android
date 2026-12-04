package io.lightlyapp.browser

import android.content.Context
import android.media.MediaCodec
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.decoder.CryptoInfo
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter
import java.nio.ByteBuffer

internal class LiveVideoSamples {
    data class Rates(
        val fps: Double?,
        val fieldsPerSecond: Double?,
        val samplesPerSecond: Double,
        val bitrate: Long,
    )

    @Volatile var rates: Rates? = null
        private set

    private var earliestUs = 0L
    private var latestUs = 0L
    private var count = 0
    private var bytes = 0L
    private var fullFrames = 0
    private var fields = 0
    private var unclassified = false

    @Synchronized
    fun record(presentationTimeUs: Long, size: Long, pictures: VideoPictureUnits?) {
        if (size <= 0 || presentationTimeUs == C.TIME_UNSET) return
        // Allow reordered frames, while excluding timestamp jumps across live periods.
        if (count > 0 && (presentationTimeUs < latestUs - 500_000 ||
                presentationTimeUs > latestUs + 2_000_000)) reset()
        if (count == 0) {
            earliestUs = presentationTimeUs
            latestUs = presentationTimeUs
        } else {
            earliestUs = minOf(earliestUs, presentationTimeUs)
            latestUs = maxOf(latestUs, presentationTimeUs)
        }
        count++
        bytes += size
        if (pictures == null) {
            unclassified = true
        } else {
            fullFrames += pictures.frames
            fields += pictures.fields
        }
        val span = latestUs - earliestUs
        if (span >= 2_000_000 && count > 1) {
            val sampleRate = (count - 1) * 1_000_000.0 / span
            val frameRate = if (!unclassified && (fullFrames > 0 || fields > 0)) {
                (fullFrames + fields / 2.0) * sampleRate / count
            } else null
            val fieldRate = if (!unclassified && fullFrames == 0 && fields > 0) fields * sampleRate / count else null
            rates = Rates(frameRate, fieldRate, sampleRate, (bytes * 8.0 * sampleRate / count).toLong())
            clearWindow()
        }
    }

    @Synchronized
    fun reset() {
        rates = null
        clearWindow()
    }

    private fun clearWindow() {
        count = 0
        bytes = 0
        fullFrames = 0
        fields = 0
        unclassified = false
    }
}

@OptIn(UnstableApi::class)
internal class LiveVideoRenderers(context: Context, private val samples: LiveVideoSamples) :
    DefaultRenderersFactory(context) {
    override fun getCodecAdapterFactory(): MediaCodecAdapter.Factory {
        val factory = super.getCodecAdapterFactory()
        return MediaCodecAdapter.Factory { configuration ->
            val adapter = factory.createAdapter(configuration)
            val format = configuration.format
            if (MimeTypes.isVideo(format.sampleMimeType)) {
                val avc = if (format.sampleMimeType == MimeTypes.VIDEO_H264) AvcPictureSamples(format.initializationData) else null
                SamplingAdapter(adapter, samples, avc)
            } else adapter
        }
    }
}

@OptIn(UnstableApi::class)
private class SamplingAdapter(
    private val adapter: MediaCodecAdapter,
    private val samples: LiveVideoSamples,
    private val avc: AvcPictureSamples?,
) : MediaCodecAdapter by adapter {
    private var inputIndex = -1
    private var inputBuffer: ByteBuffer? = null

    override fun getInputBuffer(index: Int): ByteBuffer? = adapter.getInputBuffer(index).also { buffer ->
        if (avc != null) {
            inputIndex = index
            inputBuffer = buffer
        }
    }

    override fun queueInputBuffer(index: Int, offset: Int, size: Int, presentationTimeUs: Long, flags: Int) {
        val pictures = inputBuffer?.takeIf { inputIndex == index }?.let { avc?.read(it, offset, size) }
        clearInput()
        adapter.queueInputBuffer(index, offset, size, presentationTimeUs, flags)
        record(size.toLong(), presentationTimeUs, flags, pictures)
    }

    override fun queueSecureInputBuffer(index: Int, offset: Int, info: CryptoInfo, presentationTimeUs: Long, flags: Int) {
        // Read the counts before handing the potentially reusable arrays to the adapter.
        var size = 0L
        for (i in 0 until info.numSubSamples) {
            size += (info.numBytesOfClearData?.getOrNull(i) ?: 0).toLong() +
                (info.numBytesOfEncryptedData?.getOrNull(i) ?: 0)
        }
        clearInput()
        adapter.queueSecureInputBuffer(index, offset, info, presentationTimeUs, flags)
        record(size, presentationTimeUs, flags, null)
    }

    private fun record(size: Long, presentationTimeUs: Long, flags: Int, pictures: VideoPictureUnits?) {
        val nonFrameFlags = MediaCodec.BUFFER_FLAG_CODEC_CONFIG or MediaCodec.BUFFER_FLAG_END_OF_STREAM
        if (flags and nonFrameFlags == 0) samples.record(presentationTimeUs, size, pictures)
    }

    private fun clearInput() {
        inputIndex = -1
        inputBuffer = null
    }

    override fun flush() {
        clearInput()
        samples.reset()
        adapter.flush()
    }

    override fun release() {
        clearInput()
        samples.reset()
        adapter.release()
    }
}
