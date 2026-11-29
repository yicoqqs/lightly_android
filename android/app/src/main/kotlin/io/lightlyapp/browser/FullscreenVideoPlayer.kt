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
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import kotlin.math.abs
import kotlin.math.roundToInt

internal class FullscreenVideoPlayer(
    private val activity: Activity,
    uri: Uri,
    state: Bundle?,
    onCast: () -> Unit,
) {
    private val root = FrameLayout(activity).apply { setBackgroundColor(Color.BLACK) }
    private val video = VideoView(activity)
    private val chrome = FrameLayout(activity)
    private val toolbar = LinearLayout(activity)
    private val dock = LinearLayout(activity)
    private val accent = Color.rgb(105, 224, 199)
    private val playlistId = activity.intent.getIntExtra("playlistId", -1)
    private val playlistChannel = MobileMediaActivity.playlistChannel
        ?.takeIf { playlistId >= 0 && (uri.scheme == "file" || uri.scheme == "content") }
    private val playlistDirectory = uri.path?.takeIf { uri.scheme == "file" && playlistChannel != null }
        ?.let { File(it).parentFile }
    private val documentPlaylist = uri.scheme == "content"
    private var currentUri = state?.getString("playlistSource")?.let(::playlistUri) ?: uri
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
        iconButton(R.drawable.player_playlist, activity.getString(R.string.playlist)) { showPlaylist() }
    }
    private val previousVideo = playlistChannel?.let {
        iconButton(android.R.drawable.ic_media_previous, activity.getString(R.string.previous_episode)) { requestPlaylist("previous") }
    }
    private val nextVideo = playlistChannel?.let {
        iconButton(android.R.drawable.ic_media_next, activity.getString(R.string.next_episode)) { requestPlaylist("next") }
    }
    private val playlistPanel = playlistChannel?.let {
        VideoPlaylistPanel(activity, accent,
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
    private var positionMs = (state?.getInt("positionMs") ?: activity.intent.getIntExtra("positionMs", 0))
        .coerceAtLeast(0)
    private var durationMs = 0
    private var pendingSeek = false
    private var resumed = false
    private var ended = state?.getBoolean("ended") ?: false
    private var orientationChosen = state?.getBoolean("orientationChosen") ?: false
    private var scrubbing = false
    private var controlsVisible = true
    private var speedMenu: PopupMenu? = null
    private var errorDialog: AlertDialog? = null
    private var player: MediaPlayer? = null
    private val gestures = FullscreenVideoGestures(activity, gestureSurface(), protectBottomControls = false).apply {
        onSeek = { delta -> skip(delta, precise = true) }
        onTemporaryPlaybackRate = ::setTemporaryPlaybackRate
        onLockChanged = { locked -> showControls(!locked) }
    }

    private val hideControls = Runnable {
        if (video.isPlaying && !scrubbing && speedMenu == null &&
            playlistPanel?.visibility != View.VISIBLE && accessibility?.isTouchExplorationEnabled != true) {
            showControls(false)
        }
    }
    private val tick = object : Runnable {
        override fun run() {
            capturePosition()
            if (controlsVisible && playlistPanel?.visibility != View.VISIBLE) updateTimeline()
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
        root.addView(video, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER))
        root.addView(loading, FrameLayout.LayoutParams(dp(36), dp(36), Gravity.CENTER))
        // The native controls sit above the gesture surface and receive their touches first.
        root.addView(gestures, FrameLayout.LayoutParams(-1, -1))
        buildControls()
        root.addView(chrome, FrameLayout.LayoutParams(-1, -1))
        playlistPanel?.let { root.addView(it, FrameLayout.LayoutParams(-1, -1)) }
        ViewCompat.setOnApplyWindowInsetsListener(root) { _, windowInsets ->
            val safe = windowInsets.getInsetsIgnoringVisibility(WindowInsetsCompat.Type.displayCutout())
            toolbar.setPadding(dp(8) + safe.left, dp(5) + safe.top, dp(20) + safe.right, dp(26))
            dock.setPadding(dp(12) + safe.left, dp(26), dp(12) + safe.right, dp(10) + safe.bottom)
            playlistPanel?.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            windowInsets
        }

        activity.window.setBackgroundDrawableResource(android.R.color.black)
        WindowCompat.setDecorFitsSystemWindows(activity.window, false)
        activity.setContentView(root)
        hideSystemBars()
        updateOrientation()
        updateButtons()
        updateTimeline()

        video.holder.addCallback(object : SurfaceHolder.Callback {
            override fun surfaceCreated(holder: SurfaceHolder) = Unit
            override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) = Unit

            // VideoView recreates its player when Android replaces its rendering surface.
            override fun surfaceDestroyed(holder: SurfaceHolder) {
                player = null
                gestures.cancelGesture()
                pendingSeek = false
            }
        })
        video.setOnPreparedListener { prepared ->
            player = prepared
            durationMs = prepared.duration.coerceAtLeast(0)
            if (!orientationChosen && prepared.videoWidth > 0 && prepared.videoHeight > 0) {
                orientationChosen = true
                if (prepared.videoWidth > prepared.videoHeight && !isLandscape) {
                    activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                }
            }
            prepared.setOnSeekCompleteListener {
                pendingSeek = false
                capturePosition()
                updateTimeline()
            }
            applyVolume()
            loading.visibility = View.GONE
            if (positionMs > 0 && !ended && durationMs > 0) seek(positionMs, precise = true)
            if (resumed && wantsPlayback) startPlayback()
            updateButtons()
            showControls(true)
        }
        video.setOnCompletionListener {
            ended = true
            gestures.cancelGesture()
            pendingSeek = false
            wantsPlayback = false
            positionMs = durationMs
            updateButtons()
            showControls(true)
            requestPlaylist("ended")
        }
        video.setOnErrorListener { _, _, _ ->
            player = null
            gestures.cancelGesture()
            pendingSeek = false
            loading.visibility = View.GONE
            updateButtons()
            showControls(true)
            errorDialog = AlertDialog.Builder(activity)
                .setMessage(activity.getString(R.string.could_not_play_this_video_check))
                .setPositiveButton(activity.getString(R.string.close)) { _, _ -> if (playlistPanel == null) activity.finish() }
                .setOnCancelListener { if (playlistPanel == null) activity.finish() }
                .show()
            true
        }
        video.setVideoURI(streamUri ?: currentUri)
        requestPlaylist("list")
    }

    private fun buildControls() {
        toolbar.apply {
            gravity = Gravity.CENTER_VERTICAL
            background = GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM, intArrayOf(0xD9000000.toInt(), Color.TRANSPARENT))
            addView(iconButton(R.drawable.player_back, activity.getString(R.string.back)) { activity.finish() }, LinearLayout.LayoutParams(dp(48), dp(48)))
            addView(title, LinearLayout.LayoutParams(0, -2, 1f).apply { marginStart = dp(6) })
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
                addView(time)
                addView(View(activity), LinearLayout.LayoutParams(0, 1, 1f))
                if (previousVideo != null && nextVideo != null) {
                    addView(previousVideo, LinearLayout.LayoutParams(dp(48), dp(40)))
                    addView(nextVideo, LinearLayout.LayoutParams(dp(48), dp(40)))
                    addView(View(activity), LinearLayout.LayoutParams(0, 1, 1f))
                }
                addView(duration)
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
            addView(timeline, LinearLayout.LayoutParams(-1, dp(34)))

            val buttons = LinearLayout(activity).apply { gravity = Gravity.CENTER_VERTICAL }
            for (button in listOf(playButton, rewindButton, forwardButton)) {
                buttons.addView(button, LinearLayout.LayoutParams(dp(48), dp(48)))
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
            buttons.addView(speedButton, LinearLayout.LayoutParams(dp(56), dp(48)))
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

    private fun playlistUri(path: String): Uri? {
        if (documentPlaylist) return Uri.parse(path).takeIf { it.scheme == "content" }
        val directory = playlistDirectory ?: return null
        return runCatching { File(path).canonicalFile }
            .getOrNull()?.takeIf { it.parentFile == directory && it.isFile }
            ?.let(Uri::fromFile)
    }

    private fun showPlaylist() {
        val panel = playlistPanel ?: return
        if (panel.visibility == View.VISIBLE) return
        handler.removeCallbacks(hideControls)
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
                val selected = (media?.get("path") as? String)?.let(::playlistUri)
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
                        media["positionMs"] as? Int ?: 0, media["playbackUrl"] as? String)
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
        if (uri == currentUri && player != null) {
            wantsPlayback = true
            seek(0)
            if (resumed) startPlayback()
            updateButtons()
            return
        }
        errorDialog?.dismiss()
        video.stopPlayback()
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
        video.setVideoURI(streamUri ?: currentUri)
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
            if (wantsPlayback && resumed && !scrubbing && speedMenu == null) handler.postDelayed(hideControls, 3_500)
        }
    }

    private fun startPlayback() {
        video.start()
        applySpeed()
        activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    private fun togglePlayback() {
        if (player == null) return
        wantsPlayback = !wantsPlayback
        if (wantsPlayback) {
            if (ended) seek(0)
            startPlayback()
        } else {
            video.pause()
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
            video.seekTo(positionMs)
        }
        if (revealControls) showControls(true)
    }

    private fun capturePosition() {
        if (player != null && !pendingSeek && !ended) positionMs = video.currentPosition.coerceAtLeast(0)
    }

    private fun chooseSpeed() {
        speedMenu = PopupMenu(ContextThemeWrapper(activity, android.R.style.Theme_Material), speedButton).apply {
            speeds.forEachIndexed { index, value ->
                menu.add(0, index, index, speedLabel(value))
            }
            menu.setGroupCheckable(0, true, true)
            menu.findItem(speeds.indexOf(speed))?.isChecked = true
            setOnMenuItemClickListener { item ->
                speed = speeds[item.itemId]
                if (video.isPlaying) applySpeed()
                updateButtons()
                true
            }
            setOnDismissListener {
                speedMenu = null
                showControls(true)
            }
        }
        handler.removeCallbacks(hideControls)
        speedMenu?.show()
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
        if (!resumed || !video.isPlaying || ended) return false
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
        player?.setVolume(volume, volume)
    }

    private fun updateButtons() {
        val playing = wantsPlayback && !ended && player != null
        playButton.setImageResource(if (playing) R.drawable.player_pause else R.drawable.player_play)
        playButton.contentDescription = if (playing) activity.getString(R.string.pause) else activity.getString(R.string.play)
        volumeButton.setImageResource(if (muted) R.drawable.player_muted else R.drawable.player_volume)
        volumeButton.contentDescription = if (muted) activity.getString(R.string.unmute) else activity.getString(R.string.mute)
        speedButton.text = speedLabel(speed)
        speedButton.contentDescription = activity.getString(R.string.playback_speed_value, speedLabel(speed))
        playButton.isEnabled = player != null
        castButton.isEnabled = player != null
        rewindButton.isEnabled = durationMs > 0 && video.canSeekBackward()
        forwardButton.isEnabled = durationMs > 0 && video.canSeekForward()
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
        gestures.cancelGesture()
        capturePosition()
        if (player != null) video.pause()
        activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        speedMenu?.dismiss()
        handler.removeCallbacksAndMessages(null)
    }

    fun resume() {
        resumed = true
        if (wantsPlayback && player != null) startPlayback()
        showControls(true)
        handler.post(tick)
    }

    fun saveState(state: Bundle) {
        capturePosition()
        state.putInt("positionMs", positionMs)
        state.putFloat("speed", speed)
        state.putBoolean("muted", muted)
        state.putBoolean("playing", wantsPlayback)
        state.putBoolean("ended", ended)
        state.putBoolean("orientationChosen", orientationChosen)
        localSource()?.let { state.putString("playlistSource", it) }
        state.putString("playbackUrl", streamUri?.toString())
        state.putString("videoTitle", title.text.toString())
    }

    fun resultPosition(): Int? {
        capturePosition()
        return when {
            ended -> 0
            player != null || positionMs > 0 -> positionMs
            else -> null
        }
    }

    fun wasPlaying(): Boolean = wantsPlayback && !ended

    fun localSource(): String? = if (playlistChannel == null) null
        else if (documentPlaylist) currentUri.toString() else currentUri.path

    fun release() {
        released = true
        removePlaylistBack?.invoke()
        removePlaylistBack = null
        gestures.release()
        speedMenu?.dismiss()
        errorDialog?.dismiss()
        handler.removeCallbacksAndMessages(null)
        chrome.animate().cancel()
        video.stopPlayback()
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
