package io.lightlyapp.browser

import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import java.util.WeakHashMap
import kotlin.math.roundToInt

internal class WebVideoOverlay(
    private val surface: FrameLayout,
    private val onAction: (String, Map<String, Any>) -> Unit,
) {
    private val context = surface.context
    private val script by lazy { context.assets.open("web_video_overlay.js").bufferedReader().use { it.readText() } }
    private val scan = "window.__lightlyVideoOverlay?.scan() ?? null"
    private val douyinVideoPath = Regex("/video/[0-9]{8,30}")
    private val bilibiliVideoPath = Regex("/video/(?:BV[A-Za-z0-9]{10}|av[0-9]+)/?")
    private val bilibiliHosts = setOf("www.bilibili.com", "m.bilibili.com", "bilibili.com")
    private var page: WebView? = null
    private var fullscreenControls: FrameLayout? = null
    private val fullscreenFrames = WeakHashMap<WebView, JavaScriptReplyProxy>()
    private var playbackRateRoute: Pair<WebView, JavaScriptReplyProxy?>? = null
    private var enabled = true
    private var revision = 0
    private var visibleVideo: JSONObject? = null
    private var visiblePage: String? = null
    private val tick = Runnable { refresh() }
    private val castButton = button(context.getString(R.string.cast_to_tv), "cast")
    private val downloadButton = button(context.getString(R.string.download_video), "download").apply {
        setOnLongClickListener {
            send("downloadOptions")
            true
        }
        isLongClickable = false
    }
    private val toolbar = LinearLayout(context).apply {
        visibility = View.GONE
        elevation = dp(3).toFloat()
        addView(castButton, LinearLayout.LayoutParams(dp(44), dp(44)))
        addView(downloadButton, LinearLayout.LayoutParams(dp(44), dp(44)))
    }

    fun attach(web: WebView?) {
        page = web
        fullscreenControls = null
        hide()
        (toolbar.parent as? ViewGroup)?.removeView(toolbar)
        if (web != null) {
            attachToolbar(surface, fullscreen = false)
            install(web)
        }
        schedule(0)
    }

    fun enterFullscreen(web: WebView, controls: FrameLayout) {
        if (page !== web) return
        fullscreenControls = controls
        hide()
        attachToolbar(controls, fullscreen = true)
        schedule(0)
    }

    fun leaveFullscreen(web: WebView) {
        if (page !== web || fullscreenControls == null) return
        fullscreenFrames.remove(web)
        fullscreenControls = null
        hide()
        attachToolbar(surface, fullscreen = false)
        schedule(0)
    }

    private fun attachToolbar(parent: FrameLayout, fullscreen: Boolean) {
        (toolbar.parent as? ViewGroup)?.removeView(toolbar)
        toolbar.translationX = 0f
        toolbar.translationY = 0f
        val horizontal = if (fullscreen) Gravity.RIGHT else Gravity.LEFT
        parent.addView(toolbar, FrameLayout.LayoutParams(dp(88), dp(44), Gravity.TOP or horizontal))
    }

    fun setEnabled(value: Boolean) {
        enabled = value
        hide()
        schedule(0)
    }

    fun navigationStarted(web: WebView) {
        fullscreenFrames.remove(web)
        if (page !== web) return
        hide()
        schedule(650)
    }

    fun navigationReady(web: WebView) {
        if (page !== web) return
        install(web)
        schedule(0)
    }

    fun scrolled(web: WebView) {
        if (page !== web) return
        hide()
        schedule(70)
    }

    fun pause(web: WebView, url: String) {
        if (page === web) {
            web.evaluateJavascript("window.__lightlyVideoOverlay?.pause(${JSONObject.quote(url)})", null)
        }
    }

    fun seekFullscreen(web: WebView, deltaMs: Int) {
        sendFullscreenGesture(web, deltaMs.toString(), fullscreenFrames[web])
    }

    fun setFullscreenPlaybackRate(web: WebView, rate: Float?): Boolean {
        val activeRoute = playbackRateRoute?.takeIf { it.first === web }
        if (rate == null) {
            if (activeRoute == null) return false
            playbackRateRoute = null
            return sendFullscreenGesture(web, "restore", activeRoute.second)
        }
        val route = activeRoute ?: (web to fullscreenFrames[web])
        if (!sendFullscreenGesture(web, "rate:$rate", route.second)) return false
        playbackRateRoute = route
        return true
    }

    private fun sendFullscreenGesture(web: WebView, command: String, frame: JavaScriptReplyProxy?): Boolean {
        if (page !== web || fullscreenControls == null) return false
        return runCatching {
            if (frame != null) {
                frame.postMessage(command)
            } else {
                web.evaluateJavascript("window.__lightlyVideoOverlay?.fullscreenGesture(${JSONObject.quote(command)})", null)
            }
        }.isSuccess
    }

    fun prepare(web: WebView) {
        if (WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            // Remember the fullscreen frame so native gestures reach videos inside iframes.
            WebViewCompat.addWebMessageListener(web, "LightlyVideoGesture", setOf("*")) { view, message, origin, _, frame ->
                if ((origin.scheme == "https" || origin.scheme == "http") &&
                    message.type == WebMessageCompat.TYPE_STRING) {
                    val state = message.data ?: return@addWebMessageListener
                    when (state.removeSuffix(":native")) {
                        "playing", "paused", "seeking" -> fullscreenFrames[view] = frame
                        "inactive" -> if (fullscreenFrames[view] === frame) {
                            fullscreenFrames.remove(view)
                        }
                    }
                }
            }
        }
        if (WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)) {
            WebViewCompat.addDocumentStartJavaScript(web, script, setOf("*"))
        }
    }

    private fun install(web: WebView) {
        web.evaluateJavascript(script, null)
    }

    private fun hide() {
        revision++
        visibleVideo = null
        visiblePage = null
        toolbar.visibility = View.GONE
    }

    private fun schedule(delay: Long) {
        surface.removeCallbacks(tick)
        if (enabled && page != null) surface.postDelayed(tick, delay)
    }

    private fun refresh() {
        val web = page ?: return
        val container = fullscreenControls ?: surface
        // A hidden fullscreen toolbar still needs current media data for the next tap.
        val visibleParent = (fullscreenControls?.parent as? View) ?: container
        if (!visibleParent.isShown || container.windowVisibility != View.VISIBLE ||
            (fullscreenControls == null && container.width == 0)
        ) {
            hide()
            schedule(700)
            return
        }
        val currentRevision = revision
        val topPage = web.url
        web.evaluateJavascript(scan) { raw ->
            if (page !== web || !enabled || currentRevision != revision) return@evaluateJavascript
            schedule(650)
            val data = videoData(raw)
            if (data == null || topPage != web.url) {
                hide()
                return@evaluateJavascript
            }
            visibleVideo = data
            visiblePage = topPage
            val media = webAddress(data.optString("url"))
            castButton.visibility = if (media != null || hasCastWork(data)) View.VISIBLE else View.INVISIBLE
            val extension = media?.path?.substringAfterLast('.')?.lowercase()
            val hasOptions = extension == "m3u8" || extension == "mpd"
            downloadButton.isLongClickable = hasOptions
            castButton.contentDescription = context.getString(R.string.cast_to_tv)
            downloadButton.contentDescription = context.getString(R.string.download_video)
            if (android.os.Build.VERSION.SDK_INT >= 26) {
                castButton.tooltipText = castButton.contentDescription
                downloadButton.tooltipText = if (hasOptions) context.getString(R.string.download_video_touch_and_hold_for)
                    else downloadButton.contentDescription
            }
            if (fullscreenControls == null) {
                val width = toolbar.layoutParams.width
                val height = toolbar.layoutParams.height
                toolbar.translationX = (web.width * data.getDouble("x").toFloat() - width - dp(6))
                    .coerceIn(0f, (web.width - width).coerceAtLeast(0).toFloat())
                toolbar.translationY = (web.height * data.getDouble("y").toFloat() + dp(5))
                    .coerceIn(0f, (web.height - height).coerceAtLeast(0).toFloat())
            }
            toolbar.visibility = View.VISIBLE
        }
    }

    private fun videoData(raw: String?): JSONObject? {
        val data = runCatching { JSONObject(raw ?: "") }.getOrNull() ?: return null
        return data.takeIf {
            (webAddress(it.optString("url")) != null || webAddress(it.optString("work")) != null) &&
                webAddress(it.optString("page")) != null &&
                it.optDouble("x") in 0.0..1.0 && it.optDouble("y") in 0.0..1.0
        }
    }

    private fun hasCastWork(data: JSONObject): Boolean {
        val frame = webAddress(data.optString("page")) ?: return false
        val work = webAddress(data.optString("work")) ?: return false
        if (frame.scheme != "https" || work.scheme != "https" || frame.host != work.host ||
            (frame.port != -1 && frame.port != 443) || (work.port != -1 && work.port != 443)) return false
        return when (frame.host) {
            "www.douyin.com" -> douyinVideoPath.matches(work.path.orEmpty())
            in bilibiliHosts -> work.path == frame.path && bilibiliVideoPath.matches(work.path.orEmpty())
            else -> false
        }
    }

    private fun send(action: String) {
        val web = page ?: return
        val data = visibleVideo ?: return
        if (!enabled || web.url != visiblePage) return
        val media = webAddress(data.optString("url"))
        if (action == "cast" && media == null && !hasCastWork(data)) return
        onAction(action, buildMap {
            if (media != null) put("url", media.toString())
            webAddress(data.optString("work"))?.let { put("work", it.toString()) }
            put("page", data.getString("page"))
            put("userAgent", web.settings.userAgentString)
            put("position", data.optDouble("position", 0.0).takeIf { it.isFinite() }?.coerceAtLeast(0.0) ?: 0.0)
        })
    }

    private fun button(label: String, action: String): View = VideoActionIcon(context, action == "cast").apply {
        contentDescription = label
        isFocusable = true
        if (android.os.Build.VERSION.SDK_INT >= 26) tooltipText = label
        val rippleMask = GradientDrawable().apply {
            setColor(Color.WHITE)
            cornerRadius = dp(12).toFloat()
        }
        background = RippleDrawable(ColorStateList.valueOf(0x42FFFFFF), null, rippleMask)
        setOnClickListener { send(action) }
    }

    private fun dp(value: Int) = (value * context.resources.displayMetrics.density).roundToInt()
}

private class VideoActionIcon(context: Context, cast: Boolean) : View(context) {
    private val glyph = Path().apply {
        if (cast) {
            addRoundRect(2f, 2.75f, 22f, 18.25f, 2.25f, 2.25f, Path.Direction.CW)
            moveTo(7.5f, 21.5f)
            lineTo(16.5f, 21.5f)
            moveTo(5.75f, 8.5f)
            lineTo(11.1f, 8.5f)
            moveTo(8.4f, 8.5f)
            lineTo(8.4f, 13.55f)
            moveTo(12.95f, 8.5f)
            lineTo(15.6f, 13.55f)
            lineTo(18.25f, 8.5f)
        } else {
            moveTo(8.6f, 2.1f)
            lineTo(6.7f, 2.1f)
            quadTo(2f, 2.1f, 2f, 6.8f)
            lineTo(2f, 17.1f)
            quadTo(2f, 21.8f, 6.7f, 21.8f)
            lineTo(17.3f, 21.8f)
            quadTo(22f, 21.8f, 22f, 17.1f)
            lineTo(22f, 6.8f)
            quadTo(22f, 2.1f, 17.3f, 2.1f)
            lineTo(15.4f, 2.1f)
            moveTo(12f, 6.9f)
            lineTo(12f, 16f)
            moveTo(8.25f, 12.35f)
            lineTo(12f, 16f)
            lineTo(15.75f, 12.35f)
        }
    }
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        style = Paint.Style.STROKE
        strokeWidth = 2.15f
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val contrastPaint = Paint(paint).apply {
        color = Color.argb(128, 0, 0, 0)
        strokeWidth = 3.9f
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val size = minOf(width, height) * 25f / 44f
        canvas.save()
        canvas.translate((width - size) / 2f, (height - size) / 2f)
        canvas.scale(size / 24f, size / 24f)
        canvas.drawPath(glyph, contrastPaint)
        canvas.drawPath(glyph, paint)
        canvas.restore()
    }
}
