package io.lightlyapp.browser

import android.app.Activity
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.media.AudioManager
import android.os.Build
import android.os.SystemClock
import android.provider.Settings
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.accessibility.AccessibilityManager
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.roundToInt

internal class FullscreenVideoGestures(
    private val activity: Activity,
    private val content: View,
    private val protectBottomControls: Boolean = true,
) : FrameLayout(activity) {
    private enum class Control { BRIGHTNESS, VOLUME, SEEK, FAST_PLAYBACK }

    var observeTouch: ((MotionEvent) -> Unit)? = null
    var onSeek: ((Int) -> Unit)? = null
    var onTemporaryPlaybackRate: ((Float?) -> Boolean)? = null
    var touchesControls: ((Float, Float) -> Boolean)? = null
    var onLockChanged: ((Boolean) -> Unit)? = null
    var onInfoClick: (() -> Unit)? = null
    var isLocked = false
        private set

    private val audio = activity.getSystemService(AudioManager::class.java)
    private val accessibility = activity.getSystemService(AccessibilityManager::class.java)
    private val slop = ViewConfiguration.get(activity).scaledTouchSlop
    private val originalBrightness = activity.window.attributes.screenBrightness
    private var brightnessChanged = false
    private var pending: Control? = null
    private var dragging: Control? = null
    private var downX = 0f
    private var downY = 0f
    private var downTime = 0L
    private var initialLevel = 0f
    private var rateDragX = 0f
    private var rateEdgeDistance = 0f
    private var rateSteps = 6
    private var increasingRateAtEdge = false
    private var multiplePointers = false
    private var contentAccessibility = content.importantForAccessibility
    private val buttonBounds = Rect()
    private fun sideButton(icon: Int, action: () -> Unit) = ImageButton(activity).apply {
        setImageResource(icon)
        scaleType = ImageView.ScaleType.CENTER
        val rippleMask = GradientDrawable().apply {
            shape = GradientDrawable.OVAL
            setColor(Color.WHITE)
        }
        background = RippleDrawable(ColorStateList.valueOf(0x42FFFFFF), null, rippleMask)
        setOnClickListener { action() }
    }
    private val lockButton = sideButton(R.drawable.player_lock_open, ::toggleLock)
    private val infoButton = sideButton(R.drawable.player_video_info) { onInfoClick?.invoke() }.apply {
        visibility = INVISIBLE
    }
    private val seekDirection = feedbackTextView().apply {
        visibility = GONE
        setPadding(0, 0, dp(4), 0)
    }
    private val feedbackValue = feedbackTextView().apply {
        fontFeatureSettings = "tnum"
    }
    private val seekUnit = feedbackTextView().apply {
        visibility = GONE
        setPadding(dp(4), 0, 0, 0)
    }
    private val feedback = LinearLayout(activity).apply {
        visibility = GONE
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        orientation = LinearLayout.HORIZONTAL
        layoutDirection = LAYOUT_DIRECTION_LTR
        gravity = Gravity.CENTER_VERTICAL
        setPadding(dp(16), dp(8), dp(16), dp(8))
        background = GradientDrawable().apply {
            setColor(0xCC202020.toInt())
            cornerRadius = dp(16).toFloat()
        }
        addView(seekDirection, LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT)
        addView(feedbackValue, LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT)
        addView(seekUnit, LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT)
    }
    private val seekValueWidth by lazy {
        ceil(feedbackValue.paint.measureText("88.8")).toInt()
    }
    private val hideFeedback = Runnable { feedback.visibility = GONE }
    private val increaseRateAtEdge = object : Runnable {
        override fun run() {
            if (increasingRateAtEdge) {
                rateEdgeDistance += dp(24)
            }
            if (increasingRateAtEdge && applyDragRate()) {
                postDelayed(this, 180)
            }
        }
    }
    private val startFastPlayback = Runnable {
        if (pending != null && dragging == null && onTemporaryPlaybackRate?.invoke(3f) == true) {
            val cancel = MotionEvent.obtain(
                downTime, SystemClock.uptimeMillis(), MotionEvent.ACTION_CANCEL, downX, downY, 0,
            )
            cancelContentTouch(cancel)
            dragging = Control.FAST_PLAYBACK
            rateDragX = downX
            rateEdgeDistance = 0f
            rateSteps = 6
            showPlaybackRate(3f)
        }
    }

    init {
        updateLanguage()
        addView(content, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        addView(feedback, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        val lockMargin = dp(8)
        addView(lockButton, LayoutParams(dp(48), dp(48), Gravity.LEFT or Gravity.CENTER_VERTICAL).apply {
            leftMargin = lockMargin
        })
        addView(infoButton, LayoutParams(dp(48), dp(48), Gravity.LEFT or Gravity.CENTER_VERTICAL).apply {
            leftMargin = lockMargin
            bottomMargin = dp(54)
        })
        ViewCompat.setOnApplyWindowInsetsListener(this) { _, insets ->
            val safe = insets.getInsetsIgnoringVisibility(WindowInsetsCompat.Type.displayCutout())
            val leftMargin = safe.left + lockMargin
            for (button in listOf(lockButton, infoButton)) {
                val params = button.layoutParams as LayoutParams
                if (params.leftMargin != leftMargin) {
                    params.leftMargin = leftMargin
                    button.layoutParams = params
                }
            }
            insets
        }
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        if (isLocked) return super.dispatchTouchEvent(event)
        return try {
            dispatchVideoTouch(event)
        } finally {
            if (!isLocked) observeTouch?.invoke(event)
        }
    }

    override fun onInterceptTouchEvent(event: MotionEvent): Boolean =
        if (isLocked) {
            event.actionMasked == MotionEvent.ACTION_POINTER_DOWN || !isOnButton(lockButton, event.x, event.y)
        } else super.onInterceptTouchEvent(event)

    override fun onTouchEvent(event: MotionEvent): Boolean = isLocked || super.onTouchEvent(event)

    fun isInControlArea(x: Float, y: Float): Boolean =
        isOnButton(lockButton, x, y) || isOnButton(infoButton, x, y) ||
            (protectBottomControls && y >= height - dp(56)) || touchesControls?.invoke(x, y) == true

    fun showLockButton(show: Boolean) {
        lockButton.visibility = if (show || isLocked) VISIBLE else INVISIBLE
        infoButton.visibility = if (show && !isLocked && onInfoClick != null) VISIBLE else INVISIBLE
    }

    fun showInfoSelected(show: Boolean) {
        infoButton.isSelected = show
        infoButton.contentDescription = activity.getString(
            if (show) R.string.hide_playback_video_info else R.string.show_playback_video_info,
        )
        if (Build.VERSION.SDK_INT >= 26) infoButton.tooltipText = infoButton.contentDescription
    }

    private fun isOnButton(button: ImageButton, x: Float, y: Float): Boolean {
        if (button.visibility != VISIBLE) return false
        button.getHitRect(buttonBounds)
        return buttonBounds.contains(x.toInt(), y.toInt())
    }

    private fun toggleLock() {
        isLocked = !isLocked
        cancelGesture()
        if (isLocked) contentAccessibility = content.importantForAccessibility
        content.importantForAccessibility = if (isLocked) IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            else contentAccessibility
        lockButton.setImageResource(if (isLocked) R.drawable.player_lock_closed else R.drawable.player_lock_open)
        lockButton.contentDescription = lockDescription()
        onLockChanged?.invoke(isLocked)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        updateLanguage()
    }

    private fun lockDescription() = activity.getString(
        if (isLocked) R.string.unlock_playback_controls else R.string.lock_playback_controls,
    )

    private fun updateLanguage() {
        lockButton.contentDescription = lockDescription()
        showInfoSelected(infoButton.isSelected)
        seekUnit.text = activity.getString(R.string.seconds_unit)
        val widestDirection = maxOf(
            seekDirection.paint.measureText(activity.getString(R.string.playback_seek_forward)),
            seekDirection.paint.measureText(activity.getString(R.string.playback_seek_back)),
        )
        seekDirection.setWidth(ceil(widestDirection).toInt() + seekDirection.paddingRight)
    }

    private fun dispatchVideoTouch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                cancelGesture()
                downX = event.x
                downY = event.y
                downTime = event.downTime
                multiplePointers = false
                pending = if (accessibility.isTouchExplorationEnabled || isInControlArea(downX, downY)) {
                    null
                } else if (downX < width / 2f) {
                    Control.BRIGHTNESS
                } else {
                    Control.VOLUME
                }
                if (pending != null && onTemporaryPlaybackRate != null) {
                    postDelayed(startFastPlayback, ViewConfiguration.getLongPressTimeout().toLong())
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                multiplePointers = true
                pending = null
                removeCallbacks(startFastPlayback)
                stopIncreasingRateAtEdge()
                if (dragging == Control.FAST_PLAYBACK) {
                    onTemporaryPlaybackRate?.invoke(null)
                    feedback.visibility = GONE
                }
            }
            MotionEvent.ACTION_MOVE -> {
                val vertical = downY - event.y
                val horizontal = event.x - downX
                if (abs(horizontal) > slop || abs(vertical) > slop) removeCallbacks(startFastPlayback)
                val candidate = pending
                if (candidate != null && dragging == null) {
                    if (abs(horizontal) > slop && abs(horizontal) >= abs(vertical)) {
                        pending = null
                        if (onSeek != null) {
                            takeOverTouch(event)
                            dragging = Control.SEEK
                        }
                    } else if (abs(vertical) > slop && abs(vertical) > abs(horizontal) * 1.35f) {
                        takeOverTouch(event)
                        initialLevel = if (candidate == Control.BRIGHTNESS) brightness() else volume()
                        dragging = candidate
                    }
                }
                val control = dragging
                if (control != null) {
                    if (!multiplePointers) {
                        when (control) {
                            Control.SEEK -> showSeekFeedback(seekOffset(horizontal))
                            Control.FAST_PLAYBACK -> adjustPlaybackRate(event.x)
                            else -> adjust(control, initialLevel + vertical / (height * .75f))
                        }
                    }
                    return true
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                pending = null
                removeCallbacks(startFastPlayback)
                stopIncreasingRateAtEdge()
                val control = dragging
                if (control != null) {
                    dragging = null
                    if (control == Control.SEEK || control == Control.FAST_PLAYBACK) {
                        feedback.visibility = GONE
                    }
                    if (!multiplePointers) {
                        if (control == Control.FAST_PLAYBACK) onTemporaryPlaybackRate?.invoke(null)
                        if (control == Control.SEEK && event.actionMasked == MotionEvent.ACTION_UP) {
                            val delta = seekOffset(event.x - downX)
                            if (delta != 0) onSeek?.invoke(delta)
                        }
                    }
                    return true
                }
            }
        }
        return if (dragging != null) true else super.dispatchTouchEvent(event)
    }

    private fun takeOverTouch(event: MotionEvent) {
        val cancel = MotionEvent.obtain(event)
        cancel.action = MotionEvent.ACTION_CANCEL
        cancelContentTouch(cancel)
    }

    private fun cancelContentTouch(cancel: MotionEvent) {
        super.dispatchTouchEvent(cancel)
        cancel.recycle()
    }

    // Half-second steps over a fixed 30-second span per screen width.
    private fun seekOffset(horizontal: Float): Int =
        (horizontal / width.coerceAtLeast(1) * 60f).coerceIn(-60f, 60f).roundToInt() * 500

    private fun adjustPlaybackRate(x: Float) {
        rateDragX = x
        applyDragRate()

        val atRightEdge = x >= width - dp(32) && x - downX > slop
        if (atRightEdge && !increasingRateAtEdge) {
            increasingRateAtEdge = true
            postDelayed(increaseRateAtEdge, 300)
        } else if (!atRightEdge) {
            stopIncreasingRateAtEdge()
        }
    }

    private fun applyDragRate(): Boolean {
        val distance = (rateDragX - downX + rateEdgeDistance) / dp(24).coerceAtLeast(1)
        val increase = if (distance > 0f) distance * (1f + distance / 12f) else distance
        val next = (6f + increase.toInt()).toInt().coerceAtLeast(1)
        return if (next == rateSteps) true else applyRateSteps(next)
    }

    private fun applyRateSteps(next: Int): Boolean {
        val rate = next / 2f
        if (onTemporaryPlaybackRate?.invoke(rate) != true) return false
        rateSteps = next
        showPlaybackRate(rate)
        return true
    }

    private fun stopIncreasingRateAtEdge() {
        increasingRateAtEdge = false
        removeCallbacks(increaseRateAtEdge)
    }

    private fun showPlaybackRate(rate: Float) {
        val label = rate.toString().removeSuffix(".0")
        showFeedback(activity.getString(R.string.temporary_playback_speed, label), persist = true)
    }

    private fun feedbackTextView() = TextView(activity).apply {
        textSize = 15f
        setTextColor(Color.WHITE)
        gravity = Gravity.CENTER
    }

    private fun showSeekFeedback(delta: Int) {
        val millis = abs(delta)
        val seconds = millis / 1000
        val tenths = millis % 1000 / 100
        val direction = if (delta < 0) activity.getString(R.string.playback_seek_back) else activity.getString(R.string.playback_seek_forward)
        if (seekDirection.text.toString() != direction) seekDirection.text = direction
        showFeedback("$seconds.$tenths", persist = true, isSeek = true)
    }

    private fun showFeedback(
        label: String,
        persist: Boolean = false,
        isSeek: Boolean = false,
    ) {
        val seekVisibility = if (isSeek) VISIBLE else GONE
        if (seekDirection.visibility != seekVisibility) {
            seekDirection.visibility = seekVisibility
            seekUnit.visibility = seekVisibility
            feedbackValue.gravity = if (isSeek) Gravity.END or Gravity.CENTER_VERTICAL else Gravity.CENTER
            val params = feedbackValue.layoutParams
            params.width = if (isSeek) seekValueWidth else LayoutParams.WRAP_CONTENT
            feedbackValue.layoutParams = params
        }
        if (feedbackValue.text.toString() != label) feedbackValue.text = label
        feedback.visibility = VISIBLE
        removeCallbacks(hideFeedback)
        if (!persist) postDelayed(hideFeedback, 900)
    }

    fun cancelGesture() {
        pending = null
        removeCallbacks(startFastPlayback)
        stopIncreasingRateAtEdge()
        if (dragging == Control.FAST_PLAYBACK && !multiplePointers) onTemporaryPlaybackRate?.invoke(null)
        dragging = null
        removeCallbacks(hideFeedback)
        feedback.visibility = GONE
    }

    override fun onWindowFocusChanged(hasWindowFocus: Boolean) {
        super.onWindowFocusChanged(hasWindowFocus)
        if (!hasWindowFocus) cancelGesture()
    }

    override fun onDetachedFromWindow() {
        cancelGesture()
        super.onDetachedFromWindow()
    }

    fun release() {
        cancelGesture()
        if (isLocked) content.importantForAccessibility = contentAccessibility
        if (brightnessChanged) setBrightness(originalBrightness)
    }

    private fun brightness(): Float {
        val override = activity.window.attributes.screenBrightness
        return if (override >= 0f) override else {
            Settings.System.getInt(activity.contentResolver, Settings.System.SCREEN_BRIGHTNESS, 128) / 255f
        }
    }

    private fun setBrightness(value: Float) {
        val attributes = activity.window.attributes
        if (attributes.screenBrightness == value) return
        attributes.screenBrightness = value
        activity.window.attributes = attributes
    }

    private fun volume(): Float {
        val max = audio.getStreamMaxVolume(AudioManager.STREAM_MUSIC)
        return if (max > 0) audio.getStreamVolume(AudioManager.STREAM_MUSIC) / max.toFloat() else 0f
    }

    private fun adjust(control: Control, level: Float) {
        val percent = when (control) {
            Control.BRIGHTNESS -> {
                val value = (level.coerceIn(.01f, 1f) * 100).roundToInt()
                brightnessChanged = true
                setBrightness(value / 100f)
                value
            }
            Control.VOLUME -> {
                val stream = AudioManager.STREAM_MUSIC
                val min = if (Build.VERSION.SDK_INT >= 28) audio.getStreamMinVolume(stream) else 0
                val max = audio.getStreamMaxVolume(stream)
                val value = (level.coerceIn(0f, 1f) * max).roundToInt().coerceIn(min, max)
                if (!audio.isVolumeFixed && value != audio.getStreamVolume(stream)) {
                    try {
                        audio.setStreamVolume(stream, value, 0)
                    } catch (_: SecurityException) {
                        // Honor any device policy and display the actual media volume.
                    }
                }
                (volume() * 100).roundToInt()
            }
            else -> return
        }
        val label = if (control == Control.BRIGHTNESS) activity.getString(R.string.brightness) else activity.getString(R.string.volume)
        showFeedback("$label $percent%")
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
}
