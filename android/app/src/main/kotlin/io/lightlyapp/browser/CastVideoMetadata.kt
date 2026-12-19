package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.annotation.OptIn
import androidx.core.content.ContextCompat
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.common.util.Util
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.exoplayer.MetadataRetriever
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.TrackGroupArray
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy

@OptIn(UnstableApi::class)
internal fun readCastVideoFormat(
    context: Context,
    uri: Uri,
    hls: Boolean,
    complete: (Map<String, Number>?) -> Unit,
) {
    val mime = if (hls) MimeTypes.APPLICATION_M3U8 else null
    val type = Util.inferContentTypeForUriAndMimeType(uri, mime)
    if (type != C.CONTENT_TYPE_OTHER && type != C.CONTENT_TYPE_HLS) {
        complete(null)
        return
    }
    val http = DefaultHttpDataSource.Factory()
        .setConnectTimeoutMs(3500)
        .setReadTimeoutMs(3500)
    val sources = DefaultMediaSourceFactory(DefaultDataSource.Factory(context, http))
        .setLoadErrorHandlingPolicy(DefaultLoadErrorHandlingPolicy(0))
    val media = MediaItem.Builder()
        .setUri(uri)
        .setMimeType(mime)
        .build()
    val retriever = MetadataRetriever.Builder(context, media)
        .setMediaSourceFactory(sources)
        .build()
    val duration = retriever.retrieveDurationUs()
    val tracks = retriever.retrieveTrackGroups()
    val handler = Handler(Looper.getMainLooper())
    val timeout = Runnable { tracks.cancel(false) }
    handler.postDelayed(timeout, 8000L)
    tracks.addListener({
        handler.removeCallbacks(timeout)
        val format = runCatching { videoFormat(tracks.get()) }.getOrNull()?.toMutableMap()
        if (duration.isDone) runCatching { duration.get() }.getOrNull()
            ?.takeIf { it > 0 }?.let { format?.put("durationUs", it) }
        retriever.close()
        complete(format)
    }, ContextCompat.getMainExecutor(context))
}

@OptIn(UnstableApi::class)
private fun videoFormat(tracks: TrackGroupArray): Map<String, Number>? {
    val formats = (0 until tracks.length)
        .map(tracks::get)
        .filter { it.type == C.TRACK_TYPE_VIDEO }
        .flatMap { group -> (0 until group.length).map(group::getFormat) }
    if (formats.isEmpty()) return null
    // On adaptive streams report only values shared by all of the video tracks.
    val size = formats.map { it.width to it.height }.distinct().singleOrNull()
    val fps = formats.map { it.frameRate }.distinct().singleOrNull()
    val bitrate = formats.map { it.averageBitrate }.distinct().singleOrNull()
    return buildMap {
        // Do not assume an adaptive playlist is HDR if variants disagree.
        formats.map { format ->
            when {
                format.sampleMimeType == MimeTypes.VIDEO_DOLBY_VISION -> 4
                format.colorInfo?.colorTransfer == C.COLOR_TRANSFER_HLG -> 3
                format.colorInfo?.colorTransfer == C.COLOR_TRANSFER_ST2084 -> 2
                format.colorInfo?.colorTransfer == C.COLOR_TRANSFER_SDR -> 1
                else -> 0
            }
        }.distinct().singleOrNull()?.let { put("color", it) }
        if (size != null && size.first > 0 && size.second > 0) {
            put("width", size.first)
            put("height", size.second)
        }
        if (fps != null && fps.isFinite() && fps > 0) put("fps", fps.toDouble())
        if (bitrate != null && bitrate > 0) put("bitrate", bitrate)
        put("videoTracks", formats.size)
    }
}
