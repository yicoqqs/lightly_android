package io.lightlyapp.browser

import android.net.Uri
import android.webkit.WebView
import androidx.webkit.ScriptHandler
import androidx.webkit.UserAgentMetadata
import androidx.webkit.WebSettingsCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import java.util.Locale

internal fun desktopSiteKey(uri: Uri?): String? {
    val host = uri?.host?.lowercase(Locale.ROOT) ?: return null
    val (prefix, domain) = host.split('.', limit = 2).let {
        it.first() to it.getOrElse(1) { "" }
    }
    return if (prefix in setOf("www", "m", "mobile") && '.' in domain) domain else host
}

/** Applies the desktop identity and viewport to one WebView. */
internal class WebDesktopMode(private val web: WebView) {
    private val mobileUserAgent by lazy { web.settings.userAgentString }
    private val mobileMetadata by lazy {
        if (WebViewFeature.isFeatureSupported(WebViewFeature.USER_AGENT_METADATA)) {
            WebSettingsCompat.getUserAgentMetadata(web.settings)
        } else null
    }
    private val desktopMetadata by lazy {
        mobileMetadata?.let {
            UserAgentMetadata.Builder(it)
                .setPlatform("Windows")
                .setPlatformVersion("10.0.0")
                .setMobile(false)
                .setModel("")
                .setArchitecture("x86")
                .setBitness(64)
                .build()
        }
    }
    private var viewportHandler: ScriptHandler? = null
    private var viewportScript: String? = null
    var site: String? = null
        private set

    fun apply(nextSite: String?): Boolean {
        val desktop = nextSite != null
        if (web.settings.useWideViewPort != desktop) web.settings.useWideViewPort = desktop
        if (web.settings.loadWithOverviewMode != desktop) web.settings.loadWithOverviewMode = desktop
        if (site == nextSite) return false
        val changed = (site != null) != desktop
        site = nextSite
        viewportHandler?.remove()
        viewportScript = nextSite?.let(::desktopViewport)
        viewportHandler = viewportScript?.takeIf {
            WebViewFeature.isFeatureSupported(WebViewFeature.DOCUMENT_START_SCRIPT)
        }?.let { WebViewCompat.addDocumentStartJavaScript(web, it, setOf("*")) }

        if (changed) {
            val mobile = mobileUserAgent
            val metadata = if (desktop) desktopMetadata else mobileMetadata
            if (metadata != null) WebSettingsCompat.setUserAgentMetadata(web.settings, metadata)
            web.settings.userAgentString = if (desktop) {
                mobile.replaceFirst(Regex("""\([^)]*\)"""), "(Windows NT 10.0; Win64; x64)")
                    .replace(" Version/4.0", "")
                    .replace(" Mobile", "")
            } else mobile
        }
        return changed
    }

    fun finishPage() {
        if (viewportHandler == null) {
            viewportScript?.let { web.evaluateJavascript(it, null) }
        }
    }

    private fun desktopViewport(host: String) = """
        (() => {
            if (window.top !== window) return;
            const hostname = location.hostname.toLowerCase();
            const site = hostname.replace(/^(?:www|m|mobile)\.(?=.+\.)/, '');
            if (site !== ${JSONObject.quote(host)}) return;
            if (document.__lightlyDesktopViewport) return;
            document.__lightlyDesktopViewport = true;
            const attach = () => {
                const head = document.head;
                const update = () => {
                    const viewports = head.querySelectorAll('meta[name="viewport" i]');
                    if (!viewports.length) {
                        const viewport = document.createElement('meta');
                        viewport.name = 'viewport';
                        viewport.content = 'width=980';
                        head.appendChild(viewport);
                    }
                    for (const viewport of viewports) {
                        if (viewport.content !== 'width=980') viewport.content = 'width=980';
                    }
                };
                update();
                new MutationObserver(update).observe(head, {
                    subtree: true, childList: true, attributes: true,
                    attributeFilter: ['name', 'content']
                });
            };
            if (document.head) {
                attach();
            } else {
                const observer = new MutationObserver(() => {
                    if (!document.head) return;
                    observer.disconnect();
                    attach();
                });
                observer.observe(document, {childList: true, subtree: true});
            }
        })();
    """.trimIndent()
}
