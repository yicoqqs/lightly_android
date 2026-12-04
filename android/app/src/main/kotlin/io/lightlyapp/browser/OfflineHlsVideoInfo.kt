package io.lightlyapp.browser

import android.media.MediaDataSource
import android.net.Uri
import java.io.File
import java.nio.ByteBuffer
import java.nio.channels.FileChannel

private val offlinePart = Regex("[0-9]+")
private val mapUri = Regex("""^#EXT-X-MAP:URI="([^"]+)"$""")

internal fun readOfflineHlsPlaybackFormat(
    uri: Uri,
    positionMs: Int,
    playerSize: Pair<Int, Int>?,
): PlaybackVideoFormat? = runCatching {
    if (uri.scheme != "file") return@runCatching null
    val manifest = File(uri.path ?: return@runCatching null).canonicalFile
    val folder = manifest.parentFile ?: return@runCatching null
    val parts = File(folder, "segments").canonicalFile
    if (parts.parentFile != folder || !parts.isDirectory) return@runCatching null

    val main = readOfflinePlaylist(manifest, requireMarker = true) ?: return@runCatching null
    val picture = main.any { it == "segments/picture.m3u8" }
    val lines = if (picture) {
        val videoPlaylist = File(parts, "picture.m3u8").canonicalFile
        if (videoPlaylist.parentFile != parts) return@runCatching null
        readOfflinePlaylist(videoPlaylist) ?: return@runCatching null
    } else main
    val prefix = if (picture) "" else "segments/"
    val segments = offlineVideoSegments(lines, prefix)
    var remaining = positionMs.coerceAtLeast(0) / 1000.0
    val current = segments.indexOfFirst { segment ->
        remaining -= segment.durationSeconds
        remaining < 0
    }.takeIf { it >= 0 } ?: segments.lastIndex

    var format: PlaybackVideoFormat? = null
    for (index in listOf(current, current + 1, current - 1)) {
        if (Thread.currentThread().isInterrupted) break
        val segment = segments.getOrNull(index) ?: continue
        val media = readablePart(parts, segment.name) ?: continue
        val sample = if (segment.initialization == null) {
            probePlaybackFormat(playerSize) { it.setDataSource(media.path) }
        } else {
            val init = readablePart(parts, segment.initialization) ?: continue
            init.inputStream().use { header ->
                media.inputStream().use { fragment ->
                    probePlaybackFormat(playerSize) { it.setDataSource(FragmentInput(header.channel, fragment.channel)) }
                }
            }
        } ?: continue
        val previous = format
        val combined = if (previous == null) sample else previous.copy(
            size = previous.size ?: sample.size,
            fps = previous.fps ?: sample.fps,
            bitrate = previous.bitrate ?: sample.bitrate,
            estimatedFps = if (previous.fps != null) previous.estimatedFps else sample.estimatedFps,
            estimatedBitrate = if (previous.bitrate != null) previous.estimatedBitrate else sample.estimatedBitrate,
        )
        if (combined.fps != null && combined.bitrate != null) return@runCatching combined
        format = combined
    }
    format
}.getOrNull()

private fun readOfflinePlaylist(file: File, requireMarker: Boolean = false): List<String>? {
    if (!file.isFile || file.length() !in 1L..4_194_304L) return null
    val lines = file.readLines()
    if (lines.firstOrNull() != "#EXTM3U" ||
        (requireMarker && lines.getOrNull(1) != "#LIGHTLY-OFFLINE-HLS")) return null
    return lines
}

private data class OfflineVideoSegment(val name: String, val initialization: String?, val durationSeconds: Double)

private fun offlineVideoSegments(lines: List<String>, prefix: String): List<OfflineVideoSegment> {
    fun partName(reference: String): String? = reference.takeIf { it.startsWith(prefix) }
        ?.removePrefix(prefix)?.takeIf(offlinePart::matches)

    val segments = mutableListOf<OfflineVideoSegment>()
    var duration: Double? = null
    var initialization: String? = null
    for (line in lines) {
        when {
            line.startsWith("#EXTINF:") -> duration = line.substringAfter(':').substringBefore(',')
                .toDoubleOrNull()?.takeIf { it > 0 && it.isFinite() }
            line.startsWith("#EXT-X-MAP:") -> {
                val reference = mapUri.matchEntire(line)?.groupValues?.get(1) ?: return emptyList()
                initialization = partName(reference) ?: return emptyList()
            }
            !line.startsWith('#') && line.isNotBlank() -> {
                val name = partName(line) ?: return emptyList()
                val seconds = duration ?: return emptyList()
                segments.add(OfflineVideoSegment(name, initialization, seconds))
                duration = null
            }
        }
    }
    return segments
}

private fun readablePart(parts: File, name: String) = File(parts, name).canonicalFile
    .takeIf { it.parentFile == parts && it.isFile }

/** Presents a fragmented MP4 initialization section and its segment as one seekable input. */
private class FragmentInput(private val init: FileChannel, private val media: FileChannel) : MediaDataSource() {
    private val split = init.size()
    private val total = split + media.size()
    override fun getSize(): Long = total
    override fun close() = Unit // The caller owns both file channels.

    override fun readAt(position: Long, buffer: ByteArray, offset: Int, size: Int): Int {
        if (size == 0) return 0
        if (position !in 0 until total) return -1
        var read = 0
        val count = minOf(size.toLong(), total - position).toInt()
        while (read < count) {
            val cursor = position + read
            val limit = if (cursor < split) split else total
            val length = minOf((count - read).toLong(), limit - cursor).toInt()
            val target = ByteBuffer.wrap(buffer, offset + read, length)
            val n = if (cursor < split) init.read(target, cursor) else media.read(target, cursor - split)
            if (n <= 0) break
            read += n
        }
        return read.takeIf { it > 0 } ?: -1
    }
}
