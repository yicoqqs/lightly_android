package io.lightlyapp.browser

import android.app.Activity
import android.app.Dialog
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.webkit.CookieManager
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.LinearLayout
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONTokener

internal class VideoWebSessions(private val activity: Activity) {
    private val handler = Handler(Looper.getMainLooper())
    private var dialog: Dialog? = null
    private var resolverId: String? = null
    private val cookies get() = CookieManager.getInstance()

    fun handleLogin(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "hasDouyinSession" -> result.success(douyinSession() != null)
            "bilibiliWebSession" -> result.success(bilibiliCookie())
            "clearBilibiliWebSession" -> cookies.setCookie(
                "https://api.bilibili.com/",
                "SESSDATA=; Domain=bilibili.com; Path=/; Max-Age=0; Secure",
            ) {
                cookies.flush()
                result.success(null)
            }
            "openDouyin" -> {
                val previous = douyinSession()
                open(
                    url = "https://www.douyin.com/",
                    title = activity.getString(R.string.sign_in_to_douyin),
                    allowed = { it.host?.let { host -> host == "douyin.com" || host.endsWith(".douyin.com") } == true },
                    result = result,
                    inspect = { _, done ->
                        val current = douyinSession()
                        if (current != null && current != previous) done(true)
                    },
                )
            }
            "openBilibili" -> {
                val previous = sessionCookie(bilibiliCookie(), "SESSDATA")
                open(
                    url = "https://passport.bilibili.com/login",
                    title = activity.getString(R.string.sign_in_to_bilibili),
                    allowed = { it.host?.let { host -> host == "bilibili.com" || host.endsWith(".bilibili.com") } == true },
                    result = result,
                    inspect = { _, done ->
                        bilibiliCookie()?.takeIf { sessionCookie(it, "SESSDATA") != previous }?.let(done)
                    },
                )
            }
            else -> return false
        }
        return true
    }

    private fun douyinSession(): String? {
        val header = cookies.getCookie("https://www.douyin.com/")
        return sessionCookie(header, "sessionid") ?: sessionCookie(header, "sessionid_ss")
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
                if (requestId != null && resolverId == requestId) dialog?.dismiss()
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
                if (dialog != null) {
                    result.error("busy", activity.getString(R.string.the_sign_in_window_is_open), null)
                    return
                }
                resolverId = requestId
                open(
                    url = url,
                    title = activity.getString(R.string.loading_douyin_video),
                    allowed = { it.toString().substringBefore('?').substringBefore('#').trimEnd('/') == url },
                    result = result,
                    documentScript = "if (window === window.top) {\n" +
                        "window.clearDownloadPublishWork=(data)=>{window.__lightlyWork=data;};\n$script\n}",
                    inspect = { web, done ->
                        web.evaluateJavascript("window.__lightlyWork || null") { value ->
                            val work = runCatching { JSONTokener(value).nextValue() as? String }.getOrNull()
                            if (!work.isNullOrEmpty() && work.length < 65536) done(work)
                        }
                    },
                )
            }
            else -> result.notImplemented()
        }
    }

    private fun open(
        url: String,
        title: String,
        allowed: (Uri) -> Boolean,
        result: MethodChannel.Result,
        documentScript: String? = null,
        inspect: (WebView, (Any) -> Unit) -> Unit,
    ) {
        if (dialog != null) {
            result.error("busy", activity.getString(R.string.the_sign_in_window_is_open), null)
            return
        }
        val web = try {
            WebView(activity)
        } catch (_: RuntimeException) {
            resolverId = null
            result.error("runtime_unavailable", activity.getString(R.string.could_not_start_the_system_webview), null)
            return
        }
        val timeoutAt = android.os.SystemClock.uptimeMillis() + 45_000
        val resolving = resolverId != null
        val window = Dialog(activity, android.R.style.Theme_Material_Light_NoActionBar)
        dialog = window
        var returned = false
        fun done(value: Any) {
            if (returned || dialog != window) return
            returned = true
            cookies.flush()
            result.success(value)
            window.dismiss()
        }
        val poll = object : Runnable {
            override fun run() {
                if (dialog != window) return
                if (resolving && android.os.SystemClock.uptimeMillis() >= timeoutAt) {
                    returned = true
                    result.error("timed_out", activity.getString(R.string.timed_out_loading_the_douyin_video), null)
                    window.dismiss()
                    return
                }
                if (webAddress(web.url)?.let(allowed) == true) inspect(web, ::done)
                if (dialog == window) handler.postDelayed(this, 600)
            }
        }
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            if (resolving || url.contains("douyin.com")) {
                userAgentString = "Mozilla/5.0 (Linux; x86_64) AppleWebKit/537.36 " +
                    "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
            }
        }
        val injectEarly = documentScript != null &&
            WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
        if (injectEarly) {
            WebViewCompat.addDocumentStartJavaScript(web, documentScript, setOf("https://www.douyin.com"))
        }
        web.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                if (!request.isForMainFrame) return false
                return request.url.scheme != "https" || !allowed(request.url)
            }
            override fun onPageFinished(view: WebView, page: String?) {
                if (!injectEarly && documentScript != null && webAddress(page)?.let(allowed) == true) {
                    web.evaluateJavascript(documentScript, null)
                }
            }
        }
        val root = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            addView(Button(context).apply {
                text = activity.getString(R.string.close_web_session, title)
                setOnClickListener { window.dismiss() }
            })
            addView(web, LinearLayout.LayoutParams(-1, 0, 1f))
        }
        window.setContentView(root)
        window.setOnDismissListener {
            val cancelled = resolverId != null
            resolverId = null
            dialog = null
            handler.removeCallbacks(poll)
            root.removeView(web)
            web.destroy()
            if (!returned) {
                if (cancelled) result.error("cancelled", activity.getString(R.string.canceled), null)
                else result.success(null)
            }
        }
        window.show()
        window.window?.setLayout(-1, -1)
        web.loadUrl(url)
        handler.post(poll)
    }

    fun close() { dialog?.dismiss() }
}
