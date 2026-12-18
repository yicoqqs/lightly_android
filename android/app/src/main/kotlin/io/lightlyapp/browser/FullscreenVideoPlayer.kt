package io.lightlyapp.browser

import android.app.Activity
import android.app.AlertDialog
import android.content.pm.ActivityInfo
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.TextUtils
import android.view.ContextThemeWrapper
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityManager
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.PopupMenu
import android.widget.ProgressBar
import android.widget.SeekBar
import android.widget.TextView
import android.widget.Toast
import android.widget.VideoView
import androidx.annotation.OptIn
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.ui.PlayerView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.Future
import kotlin.math.abs
import kotlin.math.roundToInt

@OptIn(UnstableApi::class)
internal class FullscreenVideoPlayer(
    private val activity: Activity,
    uri: Uri,
    state: Bundle?,
    onCast: () -> Unit,
) {
    private val live = activity.intent.getBooleanExtra("liveTv", false)
    private val root = FrameLayout(activity).apply { setBackgroundColor(Color.BLACK) }
    private val video = if (live) null else VideoView(activity)
    private val liveSamples = if (live) LiveVideoSamples() else null
    private val livePlayer = if (live) liveTvPlayer(activity, videoSamples = liveSamples).apply {
        setAudioAttributes(AudioAttributes.DEFAULT, true)
    } else null
    private val liveView = livePlayer?.let { playback ->
        PlayerView(activity).apply {
            useController = false
            player = playback
        }
    }
    private val chrome = FrameLayout(activity)
    private val toolbar = LinearLayout(activity)
    private val dock = LinearLayout(activity)
    private val accent = Color.rgb(105, 224, 199)
    private val videoInfo = PlaybackVideoInfo(activity, accent)
    private val videoInfoWorker = Executors.newSingleThreadExecutor()
    private var videoInfoRequest: Future<*>? = null
    private var videoInfoGeneration = 0
    private var sourceInfoRequested = false
    private var sourceVideoFormat: PlaybackVideoFormat? = null
    private var frameSample: Pair<Long, Long>? = null
    private var outputFps: Double? = null
    private var lastInfoUpdate = 0L
    private var infoSamplingStartedAt = 0L
    private val playlistId = activity.intent.getIntExtra("playlistId", -1)
    private val playlistChannel = if (live) MobileMediaActivity.livePlaylistChannel
        else MobileMediaActivity.playlistChannel
            ?.takeIf { playlistId >= 0 && (uri.scheme == "file" || uri.scheme == "content") }
    private val playlistDirectory = uri.path?.takeIf { uri.scheme == "file" && playlistChannel != null }
        ?.let { path ->
            runCatching {
                val parent = File(path).canonicalFile.parentFile
                val requested = activity.intent.getStringExtra("playlistDirectory")
                    ?.let { File(it).canonicalFile }
                requested?.takeIf { it == parent || it == parent?.parentFile } ?: parent
            }.getOrNull()
        }
    private val documentPlaylist = uri.scheme == "content"
    private var currentUri = state?.let { saved ->
        saved.getString("playlistSource")?.let { playlistUri(it, saved.getString("playbackUrl")) }
    } ?: uri
    private var streamUri = localHlsUri(
        if (state == null) activity.intent.getStringExtra("playbackUrl")
        else state.getString("playbackUrl"),
        currentUri,
    )
    private val title = label(16f).apply {
        text = state?.getString("videoTitle") ?:
            activity.intent.getStringExtra("title")?.takeIf(String::isNotBlank) ?: activity.getString(R.string.video_playback)
        typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
        ellipsize = TextUtils.TruncateAt.END
        maxLines = 1
    }
    private val playlistButton = playlistChannel?.let {
        iconButton(R.drawable.player_playlist, activity.getString(if (live) R.string.tv_channels else R.string.playlist)) { showPlaylist() }
    }
    private val previousVideo = playlistChannel?.let {
        iconButton(android.R.drawable.ic_media_previous, activity.getString(if (live) R.string.previous_tv_channel else R.string.previous_episode)) { requestPlaylist("previous") }
    }
    private val nextVideo = playlistChannel?.let {
        iconButton(android.R.drawable.ic_media_next, activity.getString(if (live) R.string.next_tv_channel else R.string.next_episode)) { requestPlaylist("next") }
    }
    private val playlistPanel = playlistChannel?.let {
        VideoPlaylistPanel(activity, accent,
            live = live,
            select = { requestPlaylist("select", it) },
            changeMode = { requestPlaylist("mode", it) },
            close = { closePlaylist() },
        )
    }
    private var removePlaylistBack: (() -> Unit)? = null
    private var playlistBusy = false
    private var autoNextPending = false
    private var hasPreviousVideo = false
    private var hasNextVideo = false
    private var released = false
    private val time = label(12f)
    private val duration = label(12f, Color.LTGRAY)
    private val timeline = SeekBar(activity)
    private val playButton = iconButton(R.drawable.player_play, activity.getString(R.string.play)) { togglePlayback() }
    private val rewindButton = iconButton(R.drawable.player_rewind, activity.getString(R.string.seek_back_ten_seconds)) { skip(-10_000) }
    private val forwardButton = iconButton(R.drawable.player_forward, activity.getString(R.string.seek_forward_ten_seconds)) { skip(10_000) }
    private val volumeButton = iconButton(R.drawable.player_volume, activity.getString(R.string.mute)) { toggleMute() }
    private val rotateButton = iconButton(R.drawable.player_rotate, activity.getString(R.string.play_in_landscape)) { rotate() }
    private val castButton = iconButton(R.drawable.player_cast, activity.getString(R.string.cast_to_tv), onCast)
    private val speedButton = label(14f)
    private val hdrButton = label(13f).apply {
        gravity = Gravity.CENTER
        typeface = Typeface.DEFAULT_BOLD
        background = buttonRipple()
        isFocusable = true
        visibility = View.GONE
        setOnClickListener { chooseHdrMode() }
    }
    private var hdrMode = HdrMode.entries.find { it.name == state?.getString("hdrMode") } ?: HdrMode.AUTO
    private var toneMapper: VideoToneMapper? = null
    private var mappingFailed = false
    private var decoderName: String? = null
    private var decoderType: Int? = null
    private val loading = ProgressBar(activity).apply {
        contentDescription = activity.getString(R.string.loading_video)
        indeterminateTintList = ColorStateList.valueOf(accent)
    }
    private val handler = Handler(Looper.getMainLooper())
    private val accessibility = activity.getSystemService(AccessibilityManager::class.java)
    private val speeds = listOf(0.5f, 0.75f, 1f, 1.25f, 1.5f, 2f)
    private var speed = state?.getFloat("speed", 1f) ?: 1f
    private var temporaryPlaybackRate: Float? = null
    private var fastSeekRate: Float? = null
    private var fastSeekStartMs = 0.0
    private var fastSeekStartedAt = 0L
    private var rejectedPlaybackRate = Float.POSITIVE_INFINITY
    private var muted = state?.getBoolean("muted") ?: false
    private var wantsPlayback = state?.getBoolean("playing", true) ?: activity.intent.getBooleanExtra("playing", true)
    private var positionMs = if (live) 0 else
        (state?.getInt("positionMs") ?: activity.intent.getIntExtra("positionMs", 0)).coerceAtLeast(0)
    private var durationMs = 0
    private var pendingSeek = false
    private var resumed = false
    private var ended = state?.getBoolean("ended") ?: false
    private var orientationChosen = state?.getBoolean("orientationChosen") ?: false
    private var scrubbing = false
    private var controlsVisible = true
    private var controlMenu: PopupMenu? = null
    private var errorDialog: AlertDialog? = null
    @Volatile private var lastLiveFrameAt = 0L
    private var liveWaitStartedAt = 0L
    private var player: MediaPlayer? = null
    private val isReady get() = livePlayer?.let { it.playbackState == Player.STATE_READY } ?: (player != null)
    private val isPlaying get() = livePlayer?.isPlaying ?: (video?.isPlaying == true)
    private val canTogglePlayback get() = livePlayer?.let { it.playbackState != Player.STATE_IDLE } ?: isReady
    private val gestures = FullscreenVideoGestures(activity, gestureSurface(), protectBottomControls = false).apply {
        if (!live) {
            onSeek = { delta -> skip(delta, precise = true) }
            onTemporaryPlaybackRate = ::setTemporaryPlaybackRate
        }
        onLockChanged = { locked -> showControls(!locked) }
        onInfoClick = ::toggleVideoInfo
    }

    private val hideControls = Runnable {
        if (isPlaying && !scrubbing && controlMenu == null && videoInfo.visibility != View.VISIBLE &&
            playlistPanel?.visibility != View.VISIBLE && accessibility?.isTouchExplorationEnabled != true) {
            showControls(false)
        }
    }
    private val tick = object : Runnable {
        override fun run() {
            capturePosition()
            livePlayer?.let(::checkLivePlayback)
            if (controlsVisible && playlistPanel?.visibility != View.VISIBLE) updateTimeline()
            if (videoInfo.visibility == View.VISIBLE && SystemClock.elapsedRealtime() - lastInfoUpdate >= 1_000) {
                updateVideoInfo(sampleFrames = true)
            }
            handler.postDelayed(this, 250)
        }
    }
    private val fastSeekTick = object : Runnable {
        override fun run() {
            val rate = fastSeekRate ?: return
            if (!resumed || ended || player == null || !wantsPlayback) return
            val target = fastSeekPosition(SystemClock.uptimeMillis(), rate).toInt()
            if (!pendingSeek) {
                capturePosition()
                if (target > positionMs) seek(target, revealControls = false)
                if (target == durationMs) return
            }
            handler.postDelayed(this, 250)
        }
    }

    init {
        root.addView(requireNotNull(liveView ?: video), FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
        root.addView(loading, FrameLayout.LayoutParams(dp(36), dp(36), Gravity.CENTER))
        // The native controls sit above the gesture surface and receive their touches first.
        root.addView(gestures, FrameLayout.LayoutParams(-1, -1))
        buildControls()
        root.addView(chrome, FrameLayout.LayoutParams(-1, -1))
        root.addView(videoInfo, FrameLayout.LayoutParams(dp(244), -2, Gravity.LEFT or Gravity.CENTER_VERTICAL).apply {
            leftMargin = dp(64)
            rightMargin = dp(12)
        })
        playlistPanel?.let { root.addView(it, FrameLayout.LayoutParams(-1, -1)) }
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, windowInsets ->
            val safe = windowInsets.getInsetsIgnoringVisibility(WindowInsetsCompat.Type.displayCutout())
            toolbar.setPadding(dp(8) + safe.left, dp(5) + safe.top, dp(20) + safe.right, dp(26))
            dock.setPadding(dp(12) + safe.left, dp(26), dp(12) + safe.right, dp(10) + safe.bottom)
            playlistPanel?.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            val infoParams = videoInfo.layoutParams as FrameLayout.LayoutParams
            if (infoParams.leftMargin != dp(64) + safe.left || infoParams.rightMargin != dp(12) + safe.right) {
                infoParams.leftMargin = dp(64) + safe.left
                infoParams.rightMargin = dp(12) + safe.right
                videoInfo.layoutParams = infoParams
            }
            windowInsets
        }

        activity.window.setBackgroundDrawableResource(android.R.color.black)
        WindowCompat.setDecorFitsSystemWindows(activity.window, false)
        activity.setContentView(root)
        hideSystemBars()
        updateOrientation()
        updateButtons()
        updateTimeline()

        video?.let(::configureLocalVideo)
        livePlayer?.let(::configureLiveVideo)
        loadVideo()
        requestPlaylist("list")
    }

    private fun configureLocalVideo(video: VideoView) {
        video.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) = Unit
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                if (sourceVideoFormat?.color?.canMap == true) applyHdrMode()
            }

            // VideoView recreates its player when Android replaces its rendering surface.
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                releaseToneMapper()
                player = null
                gestures.cancelGesture()
                pendingSeek = false
            }
        })
        video.setOnPreparedListener { prepared ->
            player = prepared
            durationMs = prepared.duration.coerceAtLeast(0)
            chooseOrientation(prepared.videoWidth, prepared.videoHeight)
            prepared.setOnSeekCompleteListener {
                pendingSeek = false
                resetVideoFrameSample()
                capturePosition()
                updateTimeline()
            }
            applyVolume()
            // Probe local tracks even with the information panel closed. Never fetch an extra
            // network stream just to decide whether to show the HDR control.
            if (streamUri != null || currentUri.scheme == "file" || currentUri.scheme == "content") {
                requestVideoSourceInfo()
                applyHdrMode()
            }
            loading.visibility = View.GONE
            if (positionMs > 0 && !ended && durationMs > 0) seek(positionMs, precise = true)
            if (resumed && wantsPlayback) startPlayback()
            updateButtons()
            showControls(true)
            if (videoInfo.visibility == View.VISIBLE) {
                requestVideoSourceInfo()
                updateVideoInfo(sampleFrames = true)
            }
        }
        video.setOnCompletionListener { playbackEnded() }
        video.setOnErrorListener { _, _, _ ->
            releaseToneMapper()
            player = null
            showPlaybackError()
            true
        }
    }

    private fun configureLiveVideo(playback: ExoPlayer) {
        applyVolume()
        playback.setVideoFrameMetadataListener { _, _, _, _ ->
            lastLiveFrameAt = SystemClock.elapsedRealtime()
        }
        playback.addListener(object : Player.Listener {
            override fun onVideoSizeChanged(videoSize: VideoSize) {
                chooseOrientation(videoSize.width, videoSize.height)
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                loading.visibility = if (playbackState == Player.STATE_BUFFERING) View.VISIBLE else View.GONE
                if (playbackState == Player.STATE_ENDED) failLivePlayback()
                else updateButtons()
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (isPlaying) activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                else activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
            }

            override fun onPlayerError(error: PlaybackException) {
                // Some IPTV links return HLS from a URL without a playlist extension.
                if (shouldRetryLiveAsHls(playback, error)) {
                    loadVideo(forceHls = true)
                    return
                }
                val connectionFailed = error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_FAILED ||
                    error.errorCode == PlaybackException.ERROR_CODE_IO_NETWORK_CONNECTION_TIMEOUT
                failLivePlayback(if (connectionFailed) R.string.could_not_connect_to_tv_stream else null)
            }
        })
    }

    private fun checkLivePlayback(playback: ExoPlayer) {
        val expectingFrames = playback.isPlaying &&
            playback.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO)
        if (!playback.playWhenReady || playback.playbackSuppressionReason != Player.PLAYBACK_SUPPRESSION_REASON_NONE ||
            (playback.playbackState != Player.STATE_BUFFERING && !expectingFrames)) {
            liveWaitStartedAt = 0L
            return
        }
        val now = SystemClock.elapsedRealtime()
        if (liveWaitStartedAt == 0L) liveWaitStartedAt = now
        if (now - maxOf(liveWaitStartedAt, lastLiveFrameAt) >= 15_000L) {
            failLivePlayback()
        }
    }

    private fun failLivePlayback(message: Int? = null) {
        wantsPlayback = false
        livePlayer?.stop()
        playlistChannel?.invokeMethod("playbackFailed", mapOf("source" to currentUri.toString()))
        showPlaybackError(message)
    }

    private fun loadVideo(forceHls: Boolean = false) {
        videoInfoGeneration++
        videoInfoRequest?.cancel(true)
        sourceInfoRequested = false
        sourceVideoFormat = null
        hdrButton.visibility = View.GONE
        mappingFailed = false
        decoderName = null
        decoderType = null
        resetVideoFrameSample()
        val source = streamUri ?: currentUri
        if (livePlayer != null) {
            liveSamples?.reset()
            infoSamplingStartedAt = SystemClock.elapsedRealtime()
            liveWaitStartedAt = 0L
            lastLiveFrameAt = 0L
            livePlayer.setMediaItem(liveTvMediaItem(source, forceHls))
            livePlayer.playWhenReady = resumed && wantsPlayback && !ended
            livePlayer.prepare()
        } else {
            video?.setVideoURI(source)
        }
    }

    private fun chooseOrientation(width: Int, height: Int) {
        if (orientationChosen || width <= 0 || height <= 0) return
        orientationChosen = true
        if (width > height && !isLandscape) {
            activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        }
    }

    private fun playbackEnded() {
        ended = true
        gestures.cancelGesture()
        pendingSeek = false
        wantsPlayback = false
        positionMs = durationMs
        updateButtons()
        showControls(true)
        if (!live) requestPlaylist("ended")
    }

    private fun showPlaybackError(message: Int? = null) {
        gestures.cancelGesture()
        pendingSeek = false
        loading.visibility = View.GONE
        updateButtons()
        showControls(true)
        errorDialog = AlertDialog.Builder(activity)
            .setMessage(activity.getString(message ?: if (live) R.string.could_not_play_tv_channel else R.string.could_not_play_this_video_check))
            .setPositiveButton(activity.getString(R.string.close)) { _, _ -> if (playlistPanel == null) activity.finish() }
            .setOnCancelListener { if (playlistPanel == null) activity.finish() }
            .show()
    }

    private fun buildControls() {
        toolbar.apply {
            gravity = Gravity.CENTER_VERTICAL
            background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, intArrayOf(0xD9000000.toInt(), Color.TRANSPARENT))
            addView(iconButton(R.drawable.player_back, activity.getString(R.string.back)) { activity.finish() }, LinearLayout.LayoutParams(dp(48), dp(48)))
            addView(title, LinearLayout.LayoutParams(0, -2, 1f).apply { marginStart = dp(6) })
            if (!live) addView(hdrButton, LinearLayout.LayoutParams(dp(56), dp(48)))
            playlistButton?.let { addView(it, LinearLayout.LayoutParams(dp(48), dp(48))) }
            addView(rotateButton, LinearLayout.LayoutParams(dp(48), dp(48)))
            addView(castButton, LinearLayout.LayoutParams(dp(48), dp(48)))
        }
        chrome.addView(toolbar, FrameLayout.LayoutParams(-1, -2, Gravity.TOP))

        dock.apply {
            orientation = LinearLayout.VERTICAL
            background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, intArrayOf(Color.TRANSPARENT, 0xF2000000.toInt()))
            val times = LinearLayout(activity).apply {
                gravity = Gravity.CENTER_VERTICAL
                setPadding(dp(8), 0, dp(8), 0)
                addView(if (live) label(12f).apply { text = activity.getString(R.string.live_tv_status) } else time)
                addView(View(activity), LinearLayout.LayoutParams(0, 1, 1f))
                if (previousVideo != null && nextVideo != null) {
                    addView(previousVideo, LinearLayout.LayoutParams(dp(48), dp(40)))
                    addView(nextVideo, LinearLayout.LayoutParams(dp(48), dp(40)))
                    addView(View(activity), LinearLayout.LayoutParams(0, 1, 1f))
                }
                if (!live) addView(duration)
            }
            addView(times)
            timeline.apply {
                contentDescription = activity.getString(R.string.playback_progress)
                background = null
                progressDrawable = activity.getDrawable(R.drawable.player_timeline)
                thumb = activity.getDrawable(R.drawable.player_thumb)
                splitTrack = false
                progressTintList = ColorStateList.valueOf(accent)
                progressBackgroundTintList = ColorStateList.valueOf(0x60FFFFFF)
                thumbTintList = ColorStateList.valueOf(accent)
                setPadding(dp(8), 0, dp(8), 0)
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    override fun onStartTrackingTouch(seekBar: SeekBar) {
                        scrubbing = true
                        handler.removeCallbacks(hideControls)
                    }

                    override fun onProgressChanged(seekBar: SeekBar, progress: Int, fromUser: Boolean) {
                        if (!fromUser) return
                        if (scrubbing) time.text = formatTime(progress) else seek(progress)
                    }

                    override fun onStopTrackingTouch(seekBar: SeekBar) {
                        scrubbing = false
                        seek(seekBar.progress)
                    }
                })
            }
            if (!live) addView(timeline, LinearLayout.LayoutParams(-1, dp(34)))

            val buttons = LinearLayout(activity).apply { gravity = Gravity.CENTER_VERTICAL }
            buttons.addView(playButton, LinearLayout.LayoutParams(dp(48), dp(48)))
            if (!live) {
                buttons.addView(rewindButton, LinearLayout.LayoutParams(dp(48), dp(48)))
                buttons.addView(forwardButton, LinearLayout.LayoutParams(dp(48), dp(48)))
            }
            buttons.addView(View(activity), LinearLayout.LayoutParams(0, 1, 1f))
            speedButton.apply {
                gravity = Gravity.CENTER
                typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
                background = buttonRipple()
                isFocusable = true
                setOnClickListener { chooseSpeed() }
            }
            buttons.addView(volumeButton, LinearLayout.LayoutParams(dp(48), dp(48)))
            if (!live) buttons.addView(speedButton, LinearLayout.LayoutParams(dp(56), dp(48)))
            addView(buttons, LinearLayout.LayoutParams(-1, -2))
        }
        chrome.addView(dock, FrameLayout.LayoutParams(-1, -2, Gravity.BOTTOM))
    }

    private fun localHlsUri(url: String?, source: Uri): Uri? {
        if (url == null || source.scheme != "file" ||
            source.lastPathSegment?.endsWith(".m3u8", ignoreCase = true) != true) return null
        return Uri.parse(url).takeIf {
            it.scheme == "http" && it.host == "127.0.0.1" && it.port > 0 &&
                it.path?.startsWith("/cast/") == true
        }
    }

    private fun playlistUri(path: String, playbackUrl: String?): Uri? {
        if (live) return webAddress(path)
        if (documentPlaylist) return Uri.parse(path).takeIf { it.scheme == "content" }
        val directory = playlistDirectory ?: return null
        return runCatching { File(path).canonicalFile }
            .getOrNull()?.takeIf {
                it.isFile && (it.parentFile == directory ||
                    (it.parentFile?.parentFile == directory &&
                        localHlsUri(playbackUrl, Uri.fromFile(it)) != null))
            }
            ?.let(Uri::fromFile)
    }

    private fun showPlaylist() {
        val panel = playlistPanel ?: return
        if (panel.visibility == View.VISIBLE) return
        handler.removeCallbacks(hideControls)
        closeVideoInfo()
        chrome.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        gestures.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        panel.visibility = View.VISIBLE
        if (Build.VERSION.SDK_INT >= 33) {
            val dispatcher = activity.onBackInvokedDispatcher
            val callback = OnBackInvokedCallback { closePlaylist() }
            dispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_OVERLAY, callback)
            removePlaylistBack = { dispatcher.unregisterOnBackInvokedCallback(callback) }
        }
        requestPlaylist("list")
    }

    fun closePlaylist(): Boolean {
        if (playlistPanel?.visibility != View.VISIBLE) return false
        playlistPanel.visibility = View.GONE
        removePlaylistBack?.invoke()
        removePlaylistBack = null
        chrome.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        gestures.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        showControls(true)
        return true
    }

    private fun requestPlaylist(action: String, index: Int? = null) {
        val channel = playlistChannel ?: return
        val path = localSource() ?: return
        if (released || activity.isFinishing) return
        if (playlistBusy) {
            if (action == "ended") autoNextPending = true
            return
        }
        playlistBusy = true
        updateEpisodeButtons()
        channel.invokeMethod(action, mapOf(
            "id" to playlistId,
            "source" to path,
            "index" to index,
            "positionMs" to (resultPosition() ?: 0),
        ), object : MethodChannel.Result {
            override fun success(result: Any?) {
                if (released || activity.isFinishing) return
                val snapshot = result as? Map<*, *>
                val media = snapshot?.get("media") as? Map<*, *>
                val playbackUrl = media?.get("playbackUrl") as? String
                val selected = (media?.get("path") as? String)?.let { playlistUri(it, playbackUrl) }
                if (media != null && selected == null) {
                    playlistError(activity.getString(R.string.could_not_open_the_video_from))
                    return
                }
                hasPreviousVideo = snapshot?.get("previous") == true
                hasNextVideo = snapshot?.get("next") == true
                playlistPanel?.update(
                    if (snapshot == null) emptyList() else
                        (snapshot["names"] as? List<*>)?.filterIsInstance<String>(),
                    snapshot?.get("currentIndex") as? Int ?: -1,
                    snapshot?.get("mode") as? Int ?: 0,
                )
                if (selected != null) {
                    autoNextPending = false
                    openPlaylistVideo(selected, media["title"] as? String ?: activity.getString(R.string.video_playback),
                        media["positionMs"] as? Int ?: 0, playbackUrl)
                }
                finishPlaylistRequest()
            }

            override fun error(code: String, message: String?, details: Any?) = playlistError(message)
            override fun notImplemented() = playlistError(null)
        })
    }

    private fun playlistError(message: String?) {
        if (released || activity.isFinishing) return
        if (message != null) Toast.makeText(activity, message, Toast.LENGTH_SHORT).show()
        finishPlaylistRequest()
    }

    private fun finishPlaylistRequest() {
        playlistBusy = false
        updateEpisodeButtons()
        if (autoNextPending) {
            autoNextPending = false
            if (ended) requestPlaylist("ended")
        }
    }

    private fun updateEpisodeButtons() {
        if (live) castButton.isEnabled = !playlistBusy
        previousVideo?.apply {
            isEnabled = !playlistBusy && hasPreviousVideo
            alpha = if (isEnabled) 1f else .35f
        }
        nextVideo?.apply {
            isEnabled = !playlistBusy && hasNextVideo
            alpha = if (isEnabled) 1f else .35f
        }
    }

    private fun openPlaylistVideo(uri: Uri, name: String, position: Int, url: String?) {
        gestures.cancelGesture()
        if (!live && uri == currentUri && player != null) {
            wantsPlayback = true
            seek(0)
            if (resumed) startPlayback()
            updateButtons()
            return
        }
        errorDialog?.dismiss()
        livePlayer?.stop()
        video?.stopPlayback()
        releaseToneMapper()
        hdrMode = HdrMode.AUTO
        currentUri = uri
        streamUri = localHlsUri(url, uri)
        title.text = name
        player = null
        positionMs = position.coerceAtLeast(0)
        durationMs = 0
        pendingSeek = false
        scrubbing = false
        ended = false
        wantsPlayback = true
        loading.visibility = View.VISIBLE
        updateButtons()
        updateTimeline()
        showControls(true)
        loadVideo()
    }

    private fun gestureSurface(): View = View(activity).apply {
        contentDescription = activity.getString(R.string.show_or_hide_playback_controls)
        isFocusable = true
        setOnClickListener { showControls(!controlsVisible) }
        val gestures = GestureDetector(activity, object : GestureDetector.SimpleOnGestureListener() {
            override fun onDown(e: MotionEvent) = true

            override fun onSingleTapConfirmed(e: MotionEvent) = performClick()

            override fun onDoubleTap(e: MotionEvent): Boolean {
                togglePlayback()
                return true
            }
        })
        setOnTouchListener { _, event -> gestures.onTouchEvent(event) }
    }

    fun hideSystemBars() {
        WindowCompat.getInsetsController(activity.window, root).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    private val isLandscape: Boolean
        get() = activity.resources.configuration.orientation == Configuration.ORIENTATION_LANDSCAPE

    fun updateOrientation() {
        rotateButton.contentDescription = if (isLandscape) activity.getString(R.string.play_in_portrait) else activity.getString(R.string.play_in_landscape)
        if (Build.VERSION.SDK_INT >= 26) rotateButton.tooltipText = rotateButton.contentDescription
        // Keep the information panel between the toolbar and the transport controls.
        val config = activity.resources.configuration
        val wide = isLandscape && config.screenWidthDp >= 600
        videoInfo.setWide(wide)
        videoInfo.layoutParams = (videoInfo.layoutParams as FrameLayout.LayoutParams).apply {
            width = dp(if (wide) 452 else 244)
            gravity = Gravity.LEFT or if (isLandscape) Gravity.TOP else Gravity.CENTER_VERTICAL
            topMargin = if (isLandscape) dp(56) else 0
            bottomMargin = if (isLandscape) dp(if (live) 104 else 136) else 0
        }
        hideSystemBars()
    }

    private fun rotate() {
        capturePosition()
        orientationChosen = true
        activity.requestedOrientation = if (isLandscape) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
            else ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
        showControls(true)
    }

    private fun showControls(show: Boolean) {
        handler.removeCallbacks(hideControls)
        if (!show || gestures.isLocked) closeVideoInfo()
        gestures.showLockButton(show)
        if (gestures.isLocked) {
            controlsVisible = false
            chrome.animate().cancel()
            chrome.alpha = 0f
            chrome.visibility = View.INVISIBLE
            return
        }
        if (controlsVisible != show) {
            controlsVisible = show
            chrome.animate().cancel()
            if (show) chrome.visibility = View.VISIBLE
            chrome.animate().alpha(if (show) 1f else 0f).setDuration(180).withEndAction {
                if (!controlsVisible) chrome.visibility = View.INVISIBLE
            }.start()
        }
        if (show) {
            if (playlistPanel?.visibility != View.VISIBLE) updateTimeline()
            if (wantsPlayback && resumed && !scrubbing && controlMenu == null && videoInfo.visibility != View.VISIBLE) {
                handler.postDelayed(hideControls, 3_500)
            }
        }
    }

    private fun toggleVideoInfo() {
        if (gestures.isLocked) return
        if (videoInfo.visibility == View.VISIBLE) {
            closeVideoInfo()
        } else {
            videoInfo.visibility = View.VISIBLE
            videoInfo.scrollTo(0, 0)
            infoSamplingStartedAt = SystemClock.elapsedRealtime()
            gestures.showInfoSelected(true)
            resetVideoFrameSample()
            requestVideoSourceInfo()
            updateVideoInfo(sampleFrames = true)
        }
        showControls(true)
    }

    private fun closeVideoInfo() {
        if (videoInfo.visibility != View.VISIBLE) return
        videoInfo.visibility = View.GONE
        gestures.showInfoSelected(false)
        resetVideoFrameSample()
    }

    private fun requestVideoSourceInfo() {
        val localPlayer = player ?: return
        if (sourceInfoRequested) return
        sourceInfoRequested = true
        val generation = videoInfoGeneration
        val offlineManifest = currentUri.takeIf { streamUri != null }
        val playerSize = videoDimensions(localPlayer.videoWidth, localPlayer.videoHeight)
        sourceVideoFormat = runCatching {
            val tracks = localPlayer.trackInfo
            val index = localPlayer.getSelectedTrack(MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_VIDEO)
            val track = tracks.getOrNull(index) ?: tracks.firstOrNull {
                it.trackType == MediaPlayer.TrackInfo.MEDIA_TRACK_TYPE_VIDEO
            }
            track?.format?.playbackVideoFormat()?.let { format ->
                if (offlineManifest != null) format.copy(bitrate = null) else format
            }
        }.getOrNull()
        val uri = streamUri ?: currentUri
        fun publish(format: PlaybackVideoFormat?) {
            if (released || generation != videoInfoGeneration || format == null) return
            val current = sourceVideoFormat
            sourceVideoFormat = PlaybackVideoFormat(
                size = format.size ?: current?.size,
                fps = current?.fps ?: format.fps,
                bitrate = current?.bitrate ?: format.bitrate,
                estimatedFps = current?.fps == null && format.estimatedFps,
                estimatedBitrate = current?.bitrate == null && format.estimatedBitrate,
                color = format.color?.takeIf { it.dynamicRange != null } ?: current?.color ?: format.color,
            )
            applyHdrMode()
            if (videoInfo.visibility == View.VISIBLE) updateVideoInfo(sampleFrames = false)
        }
        val hls = streamUri != null || uri.lastPathSegment?.endsWith(".m3u8", ignoreCase = true) == true
        if (offlineManifest != null) {
            val samplePosition = positionMs
            videoInfoRequest = videoInfoWorker.submit {
                val format = readOfflineHlsPlaybackFormat(offlineManifest, samplePosition, playerSize)
                handler.post { publish(format) }
            }
        } else if (hls || uri.scheme == "http" || uri.scheme == "https") {
            readCastVideoFormat(activity.applicationContext, uri, hls) { data ->
                if (data != null) publish(PlaybackVideoFormat(
                    size = videoDimensions(data["width"]?.toInt() ?: 0, data["height"]?.toInt() ?: 0),
                    fps = data["fps"]?.toDouble(),
                    bitrate = data["bitrate"]?.toLong(),
                ))
            }
        } else {
            val context = activity.applicationContext
            videoInfoRequest = videoInfoWorker.submit {
                val format = readLocalPlaybackFormat(context, uri, playerSize)
                handler.post { publish(format) }
            }
        }
    }

    private fun updateVideoInfo(sampleFrames: Boolean) {
        val liveFormat = livePlayer?.videoFormat
        val sample = liveSamples?.rates
        val decodedSize = livePlayer?.videoSize?.let { videoDimensions(it.width, it.height) }
            ?: player?.let { videoDimensions(it.videoWidth, it.videoHeight) }
        val format = if (liveFormat == null) sourceVideoFormat ?: PlaybackVideoFormat() else {
            val fps = liveFormat.frameRate.toDouble().takeIf { it > 0 && it.isFinite() }
            val bitrate = liveFormat.averageBitrate.toLong().takeIf { it > 0 }
            PlaybackVideoFormat(
                size = videoDimensions(liveFormat.width, liveFormat.height),
                fps = sample?.fps ?: fps,
                bitrate = bitrate ?: sample?.bitrate,
                estimatedFps = sample?.fps != null,
                estimatedBitrate = bitrate == null && sample != null,
                fieldsPerSecond = sample?.fieldsPerSecond,
                samplesPerSecond = sample?.samplesPerSecond,
                declaredFps = sample?.fps == null && fps != null,
                color = PlaybackColor(liveFormat.sampleMimeType, liveFormat.colorInfo),
            )
        }
        val surface = liveView?.videoSurfaceView ?: video
        val outputSize = if (decodedSize != null) surface?.let { videoDimensions(it.width, it.height) } else null
        if (sampleFrames) sampleVideoFrames()
        val sampling = liveFormat != null && sample == null && isPlaying &&
            SystemClock.elapsedRealtime() - infoSamplingStartedAt < 6_000
        val name = if (Build.VERSION.SDK_INT >= 26) {
            runCatching { player?.metrics?.getString(MediaPlayer.MetricsConstants.CODEC_VIDEO) }.getOrNull()
        } else null
        if (decoderName != name) {
            decoderName = name
            decoderType = decoderLabel(name)
        }
        videoInfo.showValues(format.copy(size = format.size ?: decodedSize), outputSize, outputFps, sampling,
            decoderType?.let { activity.getString(it) } ?: name, hdrModeLabel(format.color))
    }

    private fun resetVideoFrameSample() {
        frameSample = null
        outputFps = null
        lastInfoUpdate = 0L
    }

    private fun sampleVideoFrames() {
        val now = SystemClock.elapsedRealtime()
        lastInfoUpdate = now
        if (!isPlaying || pendingSeek) {
            frameSample = null
            outputFps = if (isReady && !pendingSeek) 0.0 else null
            return
        }
        val frames = renderedFrameCount() ?: run {
            frameSample = null
            outputFps = null
            return
        }
        val previous = frameSample
        frameSample = now to frames
        outputFps = previous?.let { (time, count) ->
            val elapsed = now - time
            if (elapsed > 0 && frames >= count) (frames - count) * 1000.0 / elapsed else null
        }
    }

    @Suppress("DEPRECATION")
    private fun renderedFrameCount(): Long? {
        livePlayer?.videoDecoderCounters?.let { counters ->
            counters.ensureUpdated()
            return counters.renderedOutputBufferCount.toLong()
        }
        if (Build.VERSION.SDK_INT < 26) return null
        return runCatching {
            val metrics = player?.metrics ?: return@runCatching null
            val frames = (metrics.get(MediaPlayer.MetricsConstants.FRAMES) as? Number)?.toLong()
                ?.takeIf { it > 0 } ?: return@runCatching null
            val dropped = (metrics.get(MediaPlayer.MetricsConstants.FRAMES_DROPPED) as? Number)?.toLong() ?: 0L
            (frames - dropped).coerceAtLeast(0L)
        }.getOrNull()
    }

    private fun startPlayback() {
        if (livePlayer != null) livePlayer.play() else video?.start()
        applySpeed()
        activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    private fun togglePlayback() {
        if (!canTogglePlayback) return
        wantsPlayback = !wantsPlayback
        if (wantsPlayback) {
            if (ended) {
                if (livePlayer != null) {
                    ended = false
                    livePlayer.seekToDefaultPosition()
                } else {
                    seek(0)
                }
            }
            startPlayback()
        } else {
            livePlayer?.pause()
            video?.pause()
            capturePosition()
        }
        updateButtons()
        showControls(true)
    }

    private fun skip(delta: Int, precise: Boolean = false) {
        capturePosition()
        seek((positionMs.toLong() + delta).coerceIn(0, durationMs.toLong()).toInt(), precise)
    }

    private fun seek(targetMs: Int, precise: Boolean = false, revealControls: Boolean = true) {
        val prepared = player ?: return
        if (durationMs <= 0) return
        ended = false
        positionMs = targetMs.coerceIn(0, durationMs)
        pendingSeek = true
        if (precise && Build.VERSION.SDK_INT >= 26) {
            prepared.seekTo(positionMs.toLong(), MediaPlayer.SEEK_CLOSEST)
        } else {
            video?.seekTo(positionMs)
        }
        if (revealControls) showControls(true)
    }

    private fun capturePosition() {
        if (player != null && !pendingSeek && !ended) {
            positionMs = video?.currentPosition?.coerceAtLeast(0) ?: 0
        }
    }

    private fun chooseSpeed() {
        controlMenu = PopupMenu(ContextThemeWrapper(activity, android.R.style.Theme_Material), speedButton).apply {
            speeds.forEachIndexed { index, value ->
                menu.add(0, index, index, speedLabel(value))
            }
            menu.setGroupCheckable(0, true, true)
            menu.findItem(speeds.indexOf(speed))?.isChecked = true
            setOnMenuItemClickListener { item ->
                speed = speeds[item.itemId]
                if (isPlaying) applySpeed()
                updateButtons()
                true
            }
            setOnDismissListener {
                controlMenu = null
                showControls(true)
            }
        }
        handler.removeCallbacks(hideControls)
        controlMenu?.show()
    }

    private fun supportsNative(color: PlaybackColor) =
        activity.window.decorView.display?.let { color.supportsNative(it.hdrTypes()) } ?: true

    private fun hdrModeLabel(color: PlaybackColor?): String? {
        if (color?.canMap != true || live) return color?.dynamicRange?.let { activity.getString(R.string.hdr_system) }
        if (mappingFailed) return activity.getString(R.string.hdr_system)
        if (toneMapper?.connected == false) return activity.getString(R.string.hdr_converting)
        return if (hdrMode == HdrMode.AUTO) {
            activity.getString(R.string.hdr_auto_output, if (toneMapper != null) "SDR" else "HDR")
        } else activity.getString(hdrMode.label)
    }

    private fun chooseHdrMode() {
        val color = sourceVideoFormat?.color ?: return
        if (!color.canMap || player == null) return
        controlMenu = PopupMenu(ContextThemeWrapper(activity, android.R.style.Theme_Material), hdrButton).apply {
            for (mode in HdrMode.entries) {
                menu.add(0, mode.ordinal, mode.ordinal, mode.label).isEnabled =
                    mode != HdrMode.NATIVE || supportsNative(color)
            }
            menu.setGroupCheckable(0, true, true)
            menu.findItem(hdrMode.ordinal)?.isChecked = true
            setOnMenuItemClickListener { item ->
                hdrMode = HdrMode.entries[item.itemId]
                mappingFailed = false
                applyHdrMode()
                true
            }
            setOnDismissListener {
                controlMenu = null
                showControls(true)
            }
        }
        handler.removeCallbacks(hideControls)
        controlMenu?.show()
    }

    private fun applyHdrMode() {
        val current = player ?: return
        val color = sourceVideoFormat?.color
        val available = color?.canMap == true && current.videoWidth > 0 && current.videoHeight > 0
        hdrButton.visibility = if (available) View.VISIBLE else View.GONE
        val native = available && supportsNative(color)
        if (available && !native && hdrMode == HdrMode.NATIVE) hdrMode = HdrMode.AUTO
        val map = available && !mappingFailed &&
            (hdrMode == HdrMode.SDR || (hdrMode == HdrMode.AUTO && !native))
        if (map && toneMapper == null) {
            val mapper = VideoToneMapper(current, requireNotNull(video).holder, onReady = ::refreshOutput, onFailure = {
                mappingFailed = true
                hdrMode = HdrMode.AUTO
                releaseToneMapper(restore = true)
                Toast.makeText(activity, R.string.hdr_unavailable, Toast.LENGTH_SHORT).show()
                refreshOutput()
            })
            toneMapper = mapper
            mapper.start(activity, requireNotNull(color.info))
        } else if (!map && toneMapper != null) {
            releaseToneMapper(restore = true)
            refreshOutput()
        }
        updateHdrButton()
    }

    private fun refreshOutput() {
        // A paused decoder needs to render the current frame again after switching surfaces.
        if (resumed && !wantsPlayback && !ended && !pendingSeek) seek(positionMs, precise = true)
        updateHdrButton()
        resetVideoFrameSample()
    }

    private fun updateHdrButton() {
        val mode = hdrModeLabel(sourceVideoFormat?.color) ?: return
        hdrButton.text = when {
            mappingFailed -> "HDR"
            toneMapper?.connected == false -> "…"
            toneMapper != null -> "SDR"
            else -> "HDR"
        }
        hdrButton.setTextColor(if (hdrMode == HdrMode.AUTO) Color.WHITE else accent)
        hdrButton.contentDescription = activity.getString(R.string.hdr_action, mode)
        if (videoInfo.visibility == View.VISIBLE) updateVideoInfo(sampleFrames = false)
    }

    private fun releaseToneMapper(restore: Boolean = false) {
        val previous = toneMapper ?: return
        toneMapper = null
        if (!previous.release(restore) && restore && !released) {
            // Some decoders cannot change their output surface while running.
            // Reopen the current item at the saved position without resetting the playlist.
            player = null
            pendingSeek = false
            loading.visibility = View.VISIBLE
            video?.setVideoURI(streamUri ?: currentUri)
        }
    }

    private fun setTemporaryPlaybackRate(rate: Float?): Boolean {
        if (rate == null) {
            stopFastSeek()
            rejectedPlaybackRate = Float.POSITIVE_INFINITY
            if (temporaryPlaybackRate != null) {
                temporaryPlaybackRate = null
                if (resumed && wantsPlayback && !ended) applySpeed()
            }
            return true
        }
        val current = player ?: return false
        if (!resumed || !isPlaying || ended) return false
        if (rate < rejectedPlaybackRate) {
            val applied = runCatching {
                current.playbackParams = current.playbackParams.setSpeed(rate)
                abs(current.playbackParams.speed - rate) < 0.15f
            }
            if (applied.getOrNull() == true) {
                stopFastSeek()
                temporaryPlaybackRate = rate
                return true
            }
            if (applied.isSuccess || applied.exceptionOrNull() is IllegalArgumentException) {
                rejectedPlaybackRate = rate
            }
        }
        if (rate <= speed || durationMs <= 0) return false
        val now = SystemClock.uptimeMillis()
        capturePosition()
        val previousRate = fastSeekRate
        fastSeekStartMs = if (previousRate == null) positionMs.toDouble()
            else fastSeekPosition(now, previousRate)
        fastSeekStartedAt = now
        fastSeekRate = rate
        if (previousRate == null) {
            applyVolume()
            handler.postDelayed(fastSeekTick, 250)
        }
        return true
    }

    private fun fastSeekPosition(now: Long, rate: Float): Double =
        (fastSeekStartMs + (now - fastSeekStartedAt).toDouble() * rate)
            .coerceAtMost(durationMs.toDouble())

    private fun stopFastSeek() {
        if (fastSeekRate == null) return
        fastSeekRate = null
        handler.removeCallbacks(fastSeekTick)
        applyVolume()
    }

    private fun applySpeed() {
        val rate = temporaryPlaybackRate ?: speed
        runCatching { player?.let { it.playbackParams = it.playbackParams.setSpeed(rate) } }
    }

    private fun toggleMute() {
        muted = !muted
        applyVolume()
        updateButtons()
        showControls(true)
    }

    private fun applyVolume() {
        val volume = if (muted || fastSeekRate != null) 0f else 1f
        livePlayer?.volume = volume
        player?.setVolume(volume, volume)
    }

    private fun updateButtons() {
        val playing = wantsPlayback && !ended && canTogglePlayback
        playButton.setImageResource(if (playing) R.drawable.player_pause else R.drawable.player_play)
        playButton.contentDescription = if (playing) activity.getString(R.string.pause) else activity.getString(R.string.play)
        volumeButton.setImageResource(if (muted) R.drawable.player_muted else R.drawable.player_volume)
        volumeButton.contentDescription = if (muted) activity.getString(R.string.unmute) else activity.getString(R.string.mute)
        speedButton.text = speedLabel(speed)
        speedButton.contentDescription = activity.getString(R.string.playback_speed_value, speedLabel(speed))
        playButton.isEnabled = canTogglePlayback
        if (!live) castButton.isEnabled = player != null
        rewindButton.isEnabled = durationMs > 0 && video?.canSeekBackward() == true
        forwardButton.isEnabled = durationMs > 0 && video?.canSeekForward() == true
        timeline.isEnabled = rewindButton.isEnabled || forwardButton.isEnabled
        if (!playing) activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    private fun updateTimeline() {
        if (scrubbing) return
        timeline.max = durationMs.coerceAtLeast(1)
        timeline.progress = positionMs
        val currentLabel = formatTime(positionMs)
        val totalLabel = if (durationMs > 0) formatTime(durationMs) else "--:--"
        if (!TextUtils.equals(time.text, currentLabel)) time.text = currentLabel
        if (!TextUtils.equals(duration.text, totalLabel)) duration.text = totalLabel
    }

    private fun formatTime(ms: Int): String {
        val seconds = ms / 1000
        return if (maxOf(ms, durationMs) >= 3_600_000) {
            String.format(Locale.ROOT, "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        } else {
            String.format(Locale.ROOT, "%02d:%02d", seconds / 60, seconds % 60)
        }
    }

    fun pause() {
        resumed = false
        closeVideoInfo()
        liveWaitStartedAt = 0L
        gestures.cancelGesture()
        capturePosition()
        livePlayer?.pause()
        if (player != null) video?.pause()
        activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        controlMenu?.dismiss()
        handler.removeCallbacksAndMessages(null)
    }

    fun resume() {
        resumed = true
        if (wantsPlayback && !ended && (livePlayer != null || player != null)) startPlayback()
        showControls(true)
        handler.post(tick)
    }

    fun saveState(state: Bundle) {
        capturePosition()
        state.putInt("positionMs", positionMs)
        state.putFloat("speed", speed)
        state.putString("hdrMode", hdrMode.name)
        state.putBoolean("muted", muted)
        state.putBoolean("playing", wantsPlayback)
        state.putBoolean("ended", ended)
        state.putBoolean("orientationChosen", orientationChosen)
        localSource()?.let { state.putString("playlistSource", it) }
        state.putString("playbackUrl", streamUri?.toString())
        state.putString("videoTitle", title.text.toString())
    }

    fun resultPosition(): Int? {
        if (live) return 0
        capturePosition()
        return when {
            ended -> 0
            player != null || positionMs > 0 -> positionMs
            else -> null
        }
    }

    fun wasPlaying(): Boolean = wantsPlayback && !ended

    fun localSource(): String? = if (playlistChannel == null) null
        else if (live || documentPlaylist) currentUri.toString() else currentUri.path

    fun release() {
        released = true
        videoInfoRequest?.cancel(true)
        videoInfoWorker.shutdownNow()
        removePlaylistBack?.invoke()
        removePlaylistBack = null
        gestures.release()
        controlMenu?.dismiss()
        errorDialog?.dismiss()
        handler.removeCallbacksAndMessages(null)
        chrome.animate().cancel()
        liveView?.player = null
        livePlayer?.release()
        video?.stopPlayback()
        releaseToneMapper()
    }

    private fun speedLabel(value: Float) = "${value.toString().removeSuffix(".0")}×"

    private fun label(size: Float, color: Int = Color.WHITE) = TextView(activity).apply {
        textSize = size
        setTextColor(color)
        fontFeatureSettings = "tnum"
    }

    private fun iconButton(icon: Int, name: String, onClick: () -> Unit) = ImageButton(activity).apply {
        setImageResource(icon)
        contentDescription = name
        scaleType = android.widget.ImageView.ScaleType.CENTER
        background = buttonRipple()
        setOnClickListener { onClick() }
    }

    private fun buttonRipple() = RippleDrawable(ColorStateList.valueOf(0x33FFFFFF), null,
        GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(Color.WHITE) })

    private fun dp(value: Int) = (value * activity.resources.displayMetrics.density).roundToInt()
}
