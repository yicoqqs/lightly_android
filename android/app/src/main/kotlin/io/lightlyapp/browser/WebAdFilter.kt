package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import androidx.webkit.ScriptHandler
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.util.UUID
import java.util.concurrent.Executors

internal class WebAdFilter(context: Context) {
    private val prefs = context.getSharedPreferences("web_ad_filter", Context.MODE_PRIVATE)
    @Volatile private var disabled = prefs.getStringSet("disabled", emptySet()).orEmpty().toSet()
    private val assets = context.assets
    private val script by lazy { assets.open("ad_filter/filter.js").bufferedReader().use { it.readText() } }
    private val ui = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private val rules = worker.submit<WebAdRules> { WebAdRules.load(assets) }
    private val tabs = mutableMapOf<WebView, ScriptHandler?>()
    private class Document(var configured: String? = null)
    private val documents = mutableMapOf<WebView, Document>()
    private val adSelectors = object : LinkedHashMap<Pair<String, Boolean>, String>(16, .75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<Pair<String, Boolean>, String>?) = size > 12
    }
    private data class Selection(val token: String, val origin: Uri)
    private val selections = mutableMapOf<WebView, Selection>()
    private val documentStart = WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
    private val messageListener = WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)

    fun attach(view: WebView, onSelected: (String) -> Unit) {
        installBootstrap(view)
        started(view)
        if (messageListener) {
            WebViewCompat.addWebMessageListener(view, selectionBridge, setOf("*")) { _, message, origin, mainFrame, _ ->
                if (!mainFrame) return@addWebMessageListener
                val selection = selections[view] ?: return@addWebMessageListener
                val page = webAddress(view.url) ?: return@addWebMessageListener
                val host = adHost(page) ?: return@addWebMessageListener
                if (host in disabled || !sameOrigin(origin, selection.origin) || !sameOrigin(page, origin)) {
                    return@addWebMessageListener
                }
                val payload = message.data?.takeIf { it.length <= 2048 }
                    ?.let { runCatching { JSONObject(it) }.getOrNull() } ?: return@addWebMessageListener
                if (payload.optString("token") != selection.token) return@addWebMessageListener
                val selector = payload.optString("selector")
                if (selector.length !in 1..600 || selector.any { it in "{};@\r\n" } ||
                    (!selector.startsWith('#') && !selector.startsWith("body > "))) {
                    return@addWebMessageListener
                }
                selections.remove(view)
                val updated = (manualRules(host) + selector).toList().takeLast(80)
                prefs.edit().putString("manual:$host", JSONArray(updated).toString()).apply()
                tabs.keys.forEach { tab -> if (adHost(webAddress(tab.url)) == host) applyRules(tab, tab.url) }
                onSelected(page.toString())
            }
        }
    }

    private fun installBootstrap(view: WebView) {
        tabs.remove(view)?.remove()
        tabs[view] = if (documentStart) WebViewCompat.addDocumentStartJavaScript(
            view,
            bootstrapScript(),
            setOf("*"),
        ) else null
    }

    private fun bootstrapScript(): String = "$script\nwindow.__lightlyAds?.preparePromotionPage(" +
        "${JSONArray(WebAdSiteProfile.videoSites.toList())}," +
        "${JSONArray(disabled.filter { it != WebAdSiteProfile.seniuHost && WebAdSiteProfile.includes(it) })});\n" +
        "window.__lightlyAds?.prepareSeniuPage(${JSONObject.quote(WebAdSiteProfile.seniuOrigin)}," +
        "${WebAdSiteProfile.seniuHost !in disabled});"

    fun started(view: WebView) {
        selections.remove(view)
        documents[view] = Document()
    }

    fun intercept(request: WebResourceRequest, page: Uri?): WebResourceResponse? {
        if (request.isForMainFrame || page == null || adHost(page) in disabled ||
            request.url.scheme !in setOf("http", "https")) return null
        val engine = runCatching { rules.get() }.getOrNull()
        val replacement = if (request.method.equals("GET", ignoreCase = true)) {
            WebAdSiteProfile.replacement(page, request.url)
        } else null
        if (replacement != null && WebAdRules.ExceptionKind.DOCUMENT !in engine?.pageExceptions(page).orEmpty()) {
            return WebResourceResponse("application/javascript", "utf-8", 200, "OK", mapOf("Cache-Control" to "no-store"),
                ByteArrayInputStream(replacement.toByteArray(Charsets.UTF_8)))
        }
        val blocked = runCatching { engine?.blocks(request.url, page, request.requestHeaders) == true }.getOrDefault(false)
        return if (blocked) WebResourceResponse(
            "text/plain", "utf-8", 403, "Blocked", mapOf("Cache-Control" to "no-store"), ByteArrayInputStream(ByteArray(0)),
        ) else null
    }

    fun state(host: String) = mapOf(
        "enabled" to (host !in disabled), "hidden" to manualRules(host).size, "canSelect" to messageListener,
    )

    fun setEnabled(current: WebView, host: String, enabled: Boolean) {
        disabled = if (enabled) disabled - host else disabled + host
        prefs.edit().putStringSet("disabled", disabled).apply()
        if (WebAdSiteProfile.includes(host)) tabs.keys.toList().forEach(::installBootstrap)
        tabs.keys.filter { adHost(webAddress(it.url)) == host }.forEach { view ->
            started(view)
            if (view === current) view.reload() else applyRules(view, view.url)
        }
    }

    fun beginSelection(view: WebView, page: Uri) {
        if (!messageListener || adHost(page) in disabled) return
        val selection = Selection(UUID.randomUUID().toString(), page)
        selections[view] = selection
        view.evaluateJavascript("window.__lightlyAds?.beginPicking(${JSONObject.quote(selection.token)})", null)
    }

    fun resetSelection(host: String) {
        prefs.edit().remove("manual:$host").apply()
        tabs.keys.forEach { view -> if (adHost(webAddress(view.url)) == host) applyRules(view, view.url) }
    }

    private fun manualRules(host: String): Set<String> {
        val saved = prefs.getString("manual:$host", null) ?: return emptySet()
        return runCatching {
            val json = JSONArray(saved)
            (0 until json.length()).map { json.getString(it) }.toSet()
        }.getOrDefault(emptySet())
    }

    fun applyRules(view: WebView, url: String?) {
        val page = webAddress(url) ?: return
        val host = adHost(page) ?: return
        val document = documents[view] ?: return
        val enabled = host !in disabled
        worker.execute {
            val engine = if (enabled) runCatching { rules.get() }.getOrNull() else null
            val exceptions = engine?.pageExceptions(page).orEmpty()
            val automatic = enabled && WebAdRules.ExceptionKind.DOCUMENT !in exceptions &&
                WebAdRules.ExceptionKind.ELEMENTS !in exceptions
            val generic = automatic && WebAdRules.ExceptionKind.GENERIC_ELEMENTS !in exceptions
            val automaticSelectors = if (automatic && engine != null) adSelectors.getOrPut(host to generic) {
                engine.selectorsFor(host, generic).joinToString("\n")
            } else ""
            ui.post {
                if (documents[view] !== document || webAddress(view.url) != page ||
                    (host !in disabled) != enabled) return@post
                val selectors = if (enabled) automaticSelectors + "\n" + manualRules(host).joinToString("\n") else ""
                val config = "window.__lightlyAds?.configure($enabled,${JSONObject.quote(selectors)},$automatic,$generic);"
                if (document.configured == config) return@post
                document.configured = config
                view.evaluateJavascript(if (documentStart) config else "${bootstrapScript()}\n$config", null)
            }
        }
    }

    fun close(view: WebView) {
        selections.remove(view)
        documents.remove(view)
        tabs.remove(view)?.remove()
        if (messageListener) WebViewCompat.removeWebMessageListener(view, selectionBridge)
    }

    fun dispose() {
        tabs.keys.toList().forEach(::close)
        worker.shutdown()
    }

    private fun sameOrigin(left: Uri, right: Uri): Boolean {
        fun port(uri: Uri) = if (uri.port >= 0) uri.port else if (uri.scheme == "https") 443 else 80
        return left.scheme == right.scheme && adHost(left) == adHost(right) && port(left) == port(right)
    }

    private companion object {
        const val selectionBridge = "LightlyAdSelection"
    }
}
