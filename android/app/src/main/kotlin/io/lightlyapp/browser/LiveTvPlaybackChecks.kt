package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.annotation.OptIn
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.HttpDataSource
import androidx.media3.datasource.TransferListener
import androidx.media3.exoplayer.DefaultLoadControl
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.upstream.DefaultLoadErrorHandlingPolicy
import androidx.media3.exoplayer.upstream.LoadErrorHandlingPolicy.LoadErrorInfo
import androidx.media3.exoplayer.video.PlaceholderSurface

@OptIn(UnstableApi::class)
internal fun liveTvPlayer(
    context: Context,
    probeTransfer: TransferListener? = null,
    quickProbe: Boolean = true,
    videoSamples: LiveVideoSamples? = null,
): ExoPlayer {
    val http = DefaultHttpDataSource.Factory()
        .setAllowCrossProtocolRedirects(true)
    val sources = DefaultMediaSourceFactory(DefaultDataSource.Factory(context, http))
    val renderers = videoSamples?.let { LiveVideoRenderers(context, it) } ?: DefaultRenderersFactory(context)
    val builder = ExoPlayer.Builder(
        context,
        renderers.setEnableDecoderFallback(true),
    ).setMediaSourceFactory(sources)
    if (probeTransfer != null) {
        http.setConnectTimeoutMs(if (quickProbe) 2_500 else 4_500)
            .setReadTimeoutMs(if (quickProbe) 3_500 else 6_000)
            .setTransferListener(probeTransfer)
        sources.setLoadErrorHandlingPolicy(object : DefaultLoadErrorHandlingPolicy(0) {
            override fun getRetryDelayMsFor(loadErrorInfo: LoadErrorInfo): Long = C.TIME_UNSET
        })
        // Limit read-ahead during parallel checks and keep the normal start thresholds.
        builder.setLoadControl(DefaultLoadControl.Builder().setBufferDurationsMs(
            5_000, 5_000,
            DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_MS,
            DefaultLoadControl.DEFAULT_BUFFER_FOR_PLAYBACK_AFTER_REBUFFER_MS,
        ).build())
    }
    return builder.build()
}

internal fun liveTvMediaItem(uri: Uri, forceHls: Boolean): MediaItem =
    MediaItem.Builder().setUri(uri)
        .setMimeType(if (forceHls) MimeTypes.APPLICATION_M3U8 else null).build()

internal fun shouldRetryLiveAsHls(player: ExoPlayer, error: PlaybackException): Boolean =
    error.errorCode == PlaybackException.ERROR_CODE_PARSING_CONTAINER_UNSUPPORTED &&
        player.currentMediaItem?.localConfiguration?.mimeType == null

@OptIn(UnstableApi::class)
internal class LiveTvPlaybackChecks(private val context: Context) {
    private val handler = Handler(Looper.getMainLooper())
    private val active = mutableSetOf<Check>()

    fun check(uri: Uri, quick: Boolean, complete: (String) -> Unit) {
        if (active.size >= 4) {
            complete("unverified")
            return
        }
        val check = Check(uri, quick, complete)
        active.add(check)
        try {
            check.start()
        } catch (_: RuntimeException) {
            check.finish("unverified")
        }
    }

    fun cancel() {
        active.toList().forEach { it.finish("unverified") }
    }

    private inner class Check(
        private val uri: Uri,
        private val quick: Boolean,
        private val complete: (String) -> Unit,
    ) : Player.Listener, TransferListener {
        private var surface: PlaceholderSurface? = null
        private var player: ExoPlayer? = null
        @Volatile private var latestFrameUs = C.TIME_UNSET
        @Volatile private var lastBytesAt = 0L
        private var previousFrameUs = C.TIME_UNSET
        private var firstFrameUs = C.TIME_UNSET
        private var firstFrameAt = 0L
        private var lastAdvanceAt = 0L
        private var advances = 0
        private val extendedTimeout = Runnable { finish("unverified") }
        private val timeout = Runnable {
            val now = SystemClock.elapsedRealtime()
            if (quick && (now - lastBytesAt <= 1_250L ||
                    firstFrameUs != C.TIME_UNSET && now - lastAdvanceAt <= 750L)) {
                handler.postDelayed(extendedTimeout, 4_000L)
            } else {
                finish("unverified")
            }
        }
        private val verifyPlayback = object : Runnable {
            override fun run() {
                val playback = player ?: return
                val frameUs = latestFrameUs
                val now = SystemClock.elapsedRealtime()
                if (!playback.isPlaying || frameUs == C.TIME_UNSET) {
                    firstFrameUs = C.TIME_UNSET
                } else if (firstFrameUs == C.TIME_UNSET ||
                    frameUs < previousFrameUs || now - lastAdvanceAt > 750L) {
                    firstFrameUs = frameUs
                    firstFrameAt = now
                    lastAdvanceAt = now
                    advances = 0
                } else if (frameUs > previousFrameUs) {
                    lastAdvanceAt = now
                    advances++
                    if (advances >= 6 && now - firstFrameAt >= 2_000L &&
                        frameUs - firstFrameUs >= 2_000_000L) {
                        finish("playable")
                        return
                    }
                }
                previousFrameUs = frameUs
                handler.postDelayed(this, 125L)
            }
        }

        fun start() {
            val playback = liveTvPlayer(context, this, quickProbe = quick)
            player = playback
            surface = PlaceholderSurface.newInstance(context, false)
            playback.setVideoSurface(surface)
            // Keep the player's normal audio and video track selection during the check.
            playback.volume = 0f
            playback.setVideoFrameMetadataListener { presentationTimeUs, _, _, _ ->
                latestFrameUs = presentationTimeUs
            }
            playback.addListener(this)
            playback.playWhenReady = true
            handler.postDelayed(timeout, if (quick) 5_000L else 9_000L)
            prepare(playback, forceHls = false)
        }

        private fun prepare(playback: ExoPlayer, forceHls: Boolean) {
            handler.removeCallbacks(verifyPlayback)
            latestFrameUs = C.TIME_UNSET
            previousFrameUs = C.TIME_UNSET
            firstFrameUs = C.TIME_UNSET
            playback.setMediaItem(liveTvMediaItem(uri, forceHls))
            playback.prepare()
        }

        override fun onRenderedFirstFrame() {
            handler.removeCallbacks(verifyPlayback)
            handler.post(verifyPlayback)
        }

        override fun onPlaybackStateChanged(playbackState: Int) {
            if (playbackState == Player.STATE_ENDED || playbackState == Player.STATE_READY &&
                player?.currentTracks?.isTypeSelected(C.TRACK_TYPE_VIDEO) == false) {
                finish("unverified")
            }
        }

        override fun onPlayerError(error: PlaybackException) {
            val playback = player ?: return
            if (shouldRetryLiveAsHls(playback, error)) {
                prepare(playback, forceHls = true)
                return
            }
            // The device may have run out of decoders during a parallel scan.
            if (error.errorCode == PlaybackException.ERROR_CODE_DECODER_INIT_FAILED) {
                finish("decoderBusy")
                return
            }
            val http = generateSequence(error.cause) { it.cause }
                .filterIsInstance<HttpDataSource.InvalidResponseCodeException>().firstOrNull()
            // An expired HLS segment cannot confirm that the channel itself is gone.
            val missing = http != null && http.dataSpec.uri == uri &&
                (http.responseCode == 404 || http.responseCode == 410)
            finish(if (missing) "missing" else "unverified")
        }

        override fun onTransferInitializing(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) = Unit
        override fun onTransferStart(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) = Unit
        override fun onTransferEnd(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean) = Unit

        override fun onBytesTransferred(source: DataSource, dataSpec: DataSpec, isNetwork: Boolean, bytesTransferred: Int) {
            if (bytesTransferred > 0) lastBytesAt = SystemClock.elapsedRealtime()
        }

        fun finish(status: String) {
            if (!active.remove(this)) return
            handler.removeCallbacks(timeout)
            handler.removeCallbacks(extendedTimeout)
            handler.removeCallbacks(verifyPlayback)
            player?.removeListener(this)
            player?.release()
            player = null
            surface?.release()
            complete(status)
        }
    }
}
