package io.lightlyapp.browser

import android.app.Activity
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.webkit.CookieManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.json.JSONTokener
import java.net.HttpURLConnection
import java.net.URL
import java.util.concurrent.Executors

private const val douyinProfileUrl = "https://www.douyin.com/aweme/v1/web/user/profile/self/?aid=6383"
private const val douyinUserAgent = "Mozilla/5.0 (Linux; x86_64) AppleWebKit/537.36 " +
    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

internal class VideoWebSessions(private val activity: Activity) {
    private val handler = Handler(Looper.getMainLooper())
    private val sessionWorker = Executors.newSingleThreadExecutor()
    private var resolver: DouyinResolver? = null
    private val cookies get() = CookieManager.getInstance()

    fun handleLogin(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "hasDouyinSession" -> readDouyinSession(result)
            "bilibiliWebSession" -> result.success(bilibiliCookie())
            else -> return false
        }
        return true
    }

    private fun readDouyinSession(result: MethodChannel.Result) {
        val header = cookies.getCookie(douyinProfileUrl)
        if (header.isNullOrBlank()) {
            result.success(false)
            return
        }
        sessionWorker.execute {
            val signedIn = runCatching { verifyDouyinSession(header) }.getOrNull()
            handler.post {
                if (!sessionWorker.isShutdown) result.success(signedIn)
            }
        }
    }

    private fun verifyDouyinSession(cookieHeader: String): Boolean? {
        val connection = URL(douyinProfileUrl).openConnection() as HttpURLConnection
        try {
            connection.instanceFollowRedirects = false
            connection.useCaches = false
            connection.connectTimeout = 3_000
            connection.readTimeout = 3_000
            connection.setRequestProperty("Accept", "application/json")
            connection.setRequestProperty("User-Agent", douyinUserAgent)
            connection.setRequestProperty("Referer", "https://www.douyin.com/")
            connection.setRequestProperty("Cookie", cookieHeader)
            when (connection.responseCode) {
                HttpURLConnection.HTTP_UNAUTHORIZED -> return false
                HttpURLConnection.HTTP_OK -> Unit
                else -> return null
            }
            val profile = connection.inputStream.bufferedReader().use { JSONObject(it.readText()) }
            return when (profile.optInt("status_code", -1)) {
                8 -> false // The profile endpoint reports an unauthenticated session.
                0 -> profile.optJSONObject("user")?.optString("uid")
                    ?.toLongOrNull()?.takeIf { it > 0 }?.let { true }
                else -> null
            }
        } finally {
            connection.disconnect()
        }
    }

    private fun bilibiliCookie() = cookies.getCookie("https://api.bilibili.com/")
        ?.takeIf { sessionCookie(it, "SESSDATA") != null }

    private fun sessionCookie(header: String?, name: String) =
        header?.split(';')?.firstNotNullOfOrNull { entry ->
            entry.trim().takeIf { it.startsWith("$name=") }
                ?.substringAfter('=')?.takeIf { it.isNotEmpty() }
        }

    fun handleResolver(call: MethodCall, result: MethodChannel.Result) {
        val requestId = call.argument<String>("requestId")
        when (call.method) {
            "cancel" -> {
                resolver?.takeIf { it.requestId == requestId }?.cancel()
                result.success(null)
            }
            "resolve" -> {
                val url = call.argument<String>("url")
                val script = call.argument<String>("script")
                val pattern = Regex("https://www\\.douyin\\.com/video/[0-9]{8,30}")
                if (requestId == null || url == null || !pattern.matches(url) || script.isNullOrEmpty()) {
                    result.error("invalid_work", activity.getString(R.string.invalid_douyin_video_link), null)
                    return
                }
                if (resolver != null) {
                    result.error("busy", activity.getString(R.string.douyin_resolver_busy), null)
                    return
                }
                resolve(requestId, url, script, result)
            }
            else -> result.notImplemented()
        }
    }

    private fun resolve(
        requestId: String,
        url: String,
        script: String,
        result: MethodChannel.Result,
    ) {
        val web = try {
            object : WebView(activity) {
                override fun dispatchTouchEvent(event: MotionEvent): Boolean = false
            }
        } catch (_: RuntimeException) {
            result.error("runtime_unavailable", activity.getString(R.string.could_not_start_the_system_webview), null)
            return
        }
        val request = DouyinResolver(requestId, url, web, result)
        resolver = request
        try {
            request.start(script)
        } catch (_: RuntimeException) {
            request.fail("runtime_unavailable", R.string.could_not_start_the_system_webview)
        }
    }

    private inner class DouyinResolver(
        val requestId: String,
        private val url: String,
        private val web: WebView,
        private val result: MethodChannel.Result,
    ) : Runnable {
        private val timeoutAt = SystemClock.uptimeMillis() + 45_000

        fun start(script: String) {
            web.settings.apply {
                javaScriptEnabled = true
                domStorageEnabled = true
                allowFileAccess = false
                allowContentAccess = false
                mediaPlaybackRequiresUserGesture = true
                userAgentString = douyinUserAgent
            }
            val documentScript = "if (window === window.top) {\n" +
                "window.clearDownloadPublishWork=(data)=>{window.__lightlyWork=data;};\n$script\n}"
            val injectEarly = WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
            if (injectEarly) {
                WebViewCompat.addDocumentStartJavaScript(web, documentScript, setOf("https://www.douyin.com"))
            }
            web.webViewClient = object : WebViewClient() {
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean =
                    request.isForMainFrame && !isWorkPage(request.url.toString())

                override fun onPageFinished(view: WebView, page: String?) {
                    if (!injectEarly && resolver === this@DouyinResolver && isWorkPage(page)) {
                        view.evaluateJavascript(documentScript, null)
                    }
                }

                override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
                    fail("runtime_unavailable", R.string.could_not_start_the_system_webview)
                    return true
                }
            }

            // Keep a full viewport for the page scripts while Flutter owns all visible UI.
            web.alpha = 0f
            web.isFocusableInTouchMode = false
            web.isFocusable = false
            web.importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            val content = activity.findViewById<ViewGroup>(android.R.id.content)
            content.addView(web, 0, ViewGroup.LayoutParams(-1, -1))
            web.loadUrl(url)
            handler.post(this)
        }

        override fun run() {
            if (resolver !== this) return
            if (SystemClock.uptimeMillis() >= timeoutAt) {
                fail("timed_out", R.string.timed_out_loading_the_douyin_video)
                return
            }
            if (isWorkPage(web.url)) {
                web.evaluateJavascript("window.__lightlyWork || null") { value ->
                    val work = runCatching { JSONTokener(value).nextValue() as? String }.getOrNull()
                    if (!work.isNullOrEmpty() && work.length < 65536 && finish()) {
                        cookies.flush()
                        result.success(work)
                    }
                }
            }
            if (resolver === this) handler.postDelayed(this, 600)
        }

        private fun isWorkPage(page: String?) =
            page?.substringBefore('?')?.substringBefore('#')?.trimEnd('/') == url

        private fun finish(): Boolean {
            if (resolver !== this) return false
            resolver = null
            handler.removeCallbacks(this)
            (web.parent as? ViewGroup)?.removeView(web)
            web.destroy()
            return true
        }

        fun fail(code: String, message: Int) {
            if (finish()) result.error(code, activity.getString(message), null)
        }

        fun cancel() = fail("cancelled", R.string.canceled)
    }

    fun close() {
        sessionWorker.shutdownNow()
        resolver?.cancel()
    }
}
