package io.lightlyapp.browser

import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaMuxer
import java.io.File
import java.nio.ByteBuffer

internal fun remuxDownloadVideo(periods: List<Pair<File, Long>>, output: File) {
    val writer = MediaMuxer(output.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_MPEG_4)
    val buffer = ByteBuffer.allocateDirect(8 * 1024 * 1024)
    val sample = MediaCodec.BufferInfo()
    val formats = mutableListOf<MediaFormat>()
    val tracks = mutableListOf<Int>()
    var offset = 0L
    var finished = false
    try {
        for ((input, duration) in periods) {
            val extractor = MediaExtractor()
            try {
                extractor.setDataSource(input.path)
                val sources = downloadTracks(extractor)
                if (formats.isEmpty()) {
                    for (source in sources) {
                        val format = extractor.getTrackFormat(source)
                        formats.add(format)
                        tracks.add(writer.addTrack(format))
                    }
                    writer.start()
                } else {
                    require(sources.size == formats.size)
                    sources.forEachIndexed { index, source ->
                        require(compatibleTrack(formats[index], extractor.getTrackFormat(source)))
                    }
                }
                val destinations = sources.zip(tracks).toMap()
                sources.forEach(extractor::selectTrack)
                val firstTime = extractor.sampleTime.coerceAtLeast(0L)
                var lastTime = 0L
                var hasVideo = false
                while (extractor.sampleTrackIndex >= 0) {
                    val track = extractor.sampleTrackIndex
                    buffer.clear()
                    val length = extractor.readSampleData(buffer, 0)
                    if (length < 0) break
                    val flags = if (extractor.sampleFlags and MediaExtractor.SAMPLE_FLAG_SYNC != 0) {
                        MediaCodec.BUFFER_FLAG_KEY_FRAME
                    } else 0
                    val time = (extractor.sampleTime - firstTime).coerceAtLeast(0L)
                    lastTime = maxOf(lastTime, time)
                    sample.set(0, length, offset + time, flags)
                    writer.writeSampleData(destinations.getValue(track), buffer, sample)
                    hasVideo = hasVideo || track == sources.first()
                    extractor.advance()
                }
                require(hasVideo)
                offset += maxOf(duration, lastTime + 1000L)
            } finally {
                extractor.release()
            }
        }
        writer.stop()
        finished = true
    } finally {
        try {
            writer.release()
        } finally {
            if (!finished) output.delete()
        }
    }
}

private fun downloadTracks(extractor: MediaExtractor): List<Int> {
    val types = (0 until extractor.trackCount).associateWith {
        extractor.getTrackFormat(it).getString(MediaFormat.KEY_MIME).orEmpty()
    }
    val video = types.entries.firstOrNull { it.value in setOf("video/avc", "video/hevc") }
        ?: error("No supported video track")
    val audioTracks = types.entries.filter { it.value.startsWith("audio/") }
    val audio = audioTracks.firstOrNull { it.value == "audio/mp4a-latm" }
    require(audioTracks.isEmpty() || audio != null)
    return listOfNotNull(video.key, audio?.key)
}

private fun compatibleTrack(first: MediaFormat, other: MediaFormat): Boolean {
    if (first.getString(MediaFormat.KEY_MIME) != other.getString(MediaFormat.KEY_MIME)) return false
    val dimensions = listOf(MediaFormat.KEY_WIDTH, MediaFormat.KEY_HEIGHT, MediaFormat.KEY_SAMPLE_RATE, MediaFormat.KEY_CHANNEL_COUNT)
    return dimensions.all { key ->
        val present = first.containsKey(key)
        present == other.containsKey(key) && (!present || first.getInteger(key) == other.getInteger(key))
    } && listOf("csd-0", "csd-1").all { key -> first.getByteBuffer(key) == other.getByteBuffer(key) }
}
