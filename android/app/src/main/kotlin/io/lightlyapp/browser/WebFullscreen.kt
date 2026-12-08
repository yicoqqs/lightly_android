package io.lightlyapp.browser

import android.app.Activity
import android.content.pm.ActivityInfo
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.Rect
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.accessibility.AccessibilityManager
import android.webkit.WebChromeClient
import android.webkit.WebView
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.ImageView
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import kotlin.math.roundToInt

internal class WebFullscreen(private val activity: Activity) {
    private class Session(
        val owner: WebView,
        val content: ViewGroup,
        val layer: FullscreenVideoGestures,
        val controls: FrameLayout,
        val videoOverlay: WebVideoOverlay,
        val callback: WebChromeClient.CustomViewCallback,
        val visibleBars: Int,
        val barsBehavior: Int,
        val previousFocus: View?,
    ) {
        var exitRequested = false
        var afterExit: (() -> Unit)? = null
        var removeBackCallback: (() -> Unit)? = null

        private val accessibility = layer.context.getSystemService(AccessibilityManager::class.java)
        private var controlsShown = true
        private var tapOnVideo = false
        private val taps = GestureDetector(layer.context, object : GestureDetector.SimpleOnGestureListener() {
            override fun onDown(event: MotionEvent): Boolean {
                tapOnVideo = !layer.isInControlArea(event.x, event.y)
                return true
            }

            override fun onSingleTapUp(event: MotionEvent): Boolean {
                if (!tapOnVideo || exitRequested || accessibility?.isTouchExplorationEnabled == true) return false
                showControls(!controlsShown)
                return true
            }
        }).apply { setOnDoubleTapListener(null) }

        fun startControls() {
            layer.observeTouch = { event -> taps.onTouchEvent(event) }
            layer.onLockChanged = { locked -> showControls(!locked, animate = !locked) }
        }

        fun stopControls() {
            layer.observeTouch = null
            layer.onLockChanged = null
            controls.animate().cancel()
        }

        private fun showControls(show: Boolean, animate: Boolean = true) {
            controlsShown = show
            if (!show) videoOverlay.closeVideoInfo()
            layer.showLockButton(show)
            val animation = controls.animate()
            animation.cancel()
            val hiddenY = -controls.height.toFloat()
            if (!animate) {
                controls.translationY = if (show) 0f else hiddenY
                controls.visibility = if (show) View.VISIBLE else View.INVISIBLE
                return
            }
            if (show && controls.visibility != View.VISIBLE) {
                controls.translationY = hiddenY
                controls.visibility = View.VISIBLE
            }
            animation.translationY(if (show) 0f else hiddenY)
                .setDuration(200)
                .withEndAction { if (!controlsShown) controls.visibility = View.INVISIBLE }
                .start()
        }
    }

    private data class Orientation(
        val policy: Int,
        val configuration: Int,
        var returning: Boolean = false,
    )

    private var active: Session? = null
    private var previousOrientation: Orientation? = null
    private val restoreOrientation: Runnable = object : Runnable {
        override fun run() {
            val previous = previousOrientation ?: return
            if (active != null) return
            if (activity.isFinishing || activity.isDestroyed) {
                previousOrientation = null
                return
            }
            val orientation = when (previous.configuration) {
                Configuration.ORIENTATION_PORTRAIT -> ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                Configuration.ORIENTATION_LANDSCAPE -> ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
                else -> previous.policy
            }
            if (!previous.returning && activity.resources.configuration.orientation != previous.configuration &&
                orientation != previous.policy
            ) {
                // Releasing a landscape request can leave the display in its last rotation.
                // Return to the original orientation before releasing back to the system policy.
                previous.returning = true
                activity.window.decorView.postDelayed(this, 1000)
                activity.requestedOrientation = orientation
                return
            }
            previousOrientation = null
            activity.requestedOrientation = previous.policy
        }
    }

    fun show(owner: WebView, view: View, callback: WebChromeClient.CustomViewCallback, videoOverlay: WebVideoOverlay) {
        val content = activity.findViewById<ViewGroup>(android.R.id.content)
        if (active != null || content == null || !content.isAttachedToWindow ||
            activity.isFinishing || activity.isDestroyed || view.parent != null
        ) {
            callback.onCustomViewHidden()
            return
        }
        val window = activity.window
        val insets = ViewCompat.getRootWindowInsets(content)
        val bars = listOf(WindowInsetsCompat.Type.statusBars(), WindowInsetsCompat.Type.navigationBars())
            .filter { insets?.isVisible(it) != false }
            .fold(0, Int::or)
        val controller = WindowCompat.getInsetsController(window, content)
        // Keep Chromium's fullscreen view in the same window as the original
        // WebView, so exiting doesn't also have to swap or refocus windows.
        val layer = FullscreenVideoGestures(activity, view).apply {
            setBackgroundColor(Color.BLACK)
            isClickable = true
            isFocusableInTouchMode = true
        }
        val controls = createControls()
        layer.addView(controls, FrameLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT, Gravity.TOP))
        val bounds = Rect()
        layer.touchesControls = { x, y ->
            val controlY = (y - controls.translationY).toInt()
            controls.isShown && (0 until controls.childCount).any { index ->
                val child = controls.getChildAt(index)
                child.getHitRect(bounds)
                child.visibility == View.VISIBLE && bounds.contains(x.toInt(), controlY)
            }
        }
        layer.onSeek = { deltaMs -> videoOverlay.seekFullscreen(owner, deltaMs) }
        layer.onTemporaryPlaybackRate = { rate -> videoOverlay.setFullscreenPlaybackRate(owner, rate) }
        val session = Session(owner, content, layer, controls, videoOverlay, callback, bars,
            controller.systemBarsBehavior, activity.currentFocus)
        active = session
        window.decorView.removeCallbacks(restoreOrientation)
        val previous = previousOrientation ?: Orientation(
            activity.requestedOrientation,
            activity.resources.configuration.orientation,
        )
        previous.returning = false
        previousOrientation = previous
        content.addView(layer, ViewGroup.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        ViewCompat.requestApplyInsets(layer)
        videoOverlay.enterFullscreen(owner, controls)
        layer.requestFocus()
        session.startControls()
        if (Build.VERSION.SDK_INT >= 33) {
            val dispatcher = activity.onBackInvokedDispatcher
            val back = OnBackInvokedCallback { exitFromBack() }
            dispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_OVERLAY, back)
            session.removeBackCallback = { dispatcher.unregisterOnBackInvokedCallback(back) }
        }
        hideSystemBars(session)
        activity.requestedOrientation = ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
    }

    private fun createControls() = FrameLayout(activity).apply {
        val margin = dp(8)
        val back = object : ImageButton(activity) {
            override fun onConfigurationChanged(newConfig: Configuration) {
                super.onConfigurationChanged(newConfig)
                contentDescription = activity.getString(R.string.exit_fullscreen)
                if (Build.VERSION.SDK_INT >= 26) tooltipText = contentDescription
            }
        }.apply {
            setImageResource(R.drawable.player_back)
            scaleType = ImageView.ScaleType.CENTER
            contentDescription = activity.getString(R.string.exit_fullscreen)
            if (Build.VERSION.SDK_INT >= 26) tooltipText = contentDescription
            val rippleMask = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.WHITE)
            }
            background = RippleDrawable(ColorStateList.valueOf(0x42FFFFFF), null, rippleMask)
            setOnClickListener {
                val session = active ?: return@setOnClickListener
                session.content.post { if (active === session) exitFromBack() }
            }
        }
        addView(back, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.TOP or Gravity.LEFT))
        setPadding(margin, margin, margin, 0)
        ViewCompat.setOnApplyWindowInsetsListener(this) { _, insets ->
            val safeArea = insets.getInsets(WindowInsetsCompat.Type.displayCutout())
            setPadding(safeArea.left + margin, safeArea.top + margin, safeArea.right + margin, 0)
            insets
        }
    }

    private fun dp(value: Int) = (value * activity.resources.displayMetrics.density).roundToInt()

    fun runOutsideFullscreen(owner: WebView, action: () -> Unit) {
        val session = active?.takeIf { it.owner === owner }
        if (session == null) {
            action()
        } else if (!session.exitRequested && session.afterExit == null) {
            // Flutter's dialogs cannot be displayed above the native fullscreen view.
            session.afterExit = action
            session.content.post { if (active === session) exitFromBack() }
        }
    }

    fun exitFromBack(): Boolean {
        val session = active ?: return false
        if (!session.exitRequested) {
            session.exitRequested = true
            session.callback.onCustomViewHidden()
            if (active === session) {
                session.content.postDelayed({
                    if (active === session) close(session.owner, notifyPage = false)
                }, 1000)
            }
        }
        return true
    }

    fun updateLayout() {
        val session = active
        if (session != null) {
            session.layer.postOnAnimation {
                if (active === session) hideSystemBars(session)
            }
        } else {
            val previous = previousOrientation ?: return
            if (previous.returning && activity.resources.configuration.orientation == previous.configuration) {
                activity.window.decorView.removeCallbacks(restoreOrientation)
                activity.window.decorView.postOnAnimation(restoreOrientation)
            }
        }
    }

    private fun hideSystemBars(session: Session) {
        WindowCompat.getInsetsController(activity.window, session.layer).apply {
            systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            hide(WindowInsetsCompat.Type.systemBars())
        }
    }

    fun close(owner: WebView? = null, notifyPage: Boolean = true) {
        val session = active ?: return
        if (owner != null && owner !== session.owner) return
        active = null
        session.removeBackCallback?.invoke()
        session.stopControls()
        session.layer.release()
        session.layer.removeAllViews()
        session.content.removeView(session.layer)
        session.videoOverlay.leaveFullscreen(session.owner)
        val window = activity.window
        WindowCompat.getInsetsController(window, session.content).apply {
            systemBarsBehavior = session.barsBehavior
            if (session.visibleBars != 0) show(session.visibleBars)
        }
        session.previousFocus?.takeIf { it.isAttachedToWindow }?.requestFocus()
        if (notifyPage && !session.exitRequested) session.callback.onCustomViewHidden()
        // Let WebView return rendering to the page before restoring orientation.
        // A quick re-entry cancels this pending restore and keeps the original policy.
        if (active == null) window.decorView.postOnAnimation(restoreOrientation)
        if (!notifyPage && !activity.isFinishing && !activity.isDestroyed) session.afterExit?.invoke()
    }
}
