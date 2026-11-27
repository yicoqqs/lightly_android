package io.lightlyapp.browser

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.webkit.URLUtil
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayOutputStream
import java.util.UUID
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import kotlin.math.abs
import kotlin.math.roundToInt

internal fun webAddress(value: String?): Uri? {
    val uri = value?.let(Uri::parse) ?: return null
    return uri.takeIf {
        (it.scheme == "https" || it.scheme == "http") &&
            !it.host.isNullOrEmpty() && it.userInfo == null
    }
}

private val pageImageReference = Regex("lightly-page-image:[1-9][0-9]{0,8}")

private fun galleryImageSource(value: String?): String? =
    webAddress(value)?.toString() ?: value?.takeIf(pageImageReference::matches)

internal class MobileBrowserFactory(
    private val messenger: BinaryMessenger,
    private val fullscreen: WebFullscreen,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        MobileBrowserView(context, messenger, viewId, fullscreen)
}

private class MobileBrowserView(
    private val context: Context,
    messenger: BinaryMessenger,
    viewId: Int,
    private val fullscreen: WebFullscreen,
) : PlatformView {
    private val surface = FrameLayout(context).apply { setBackgroundColor(Color.WHITE) }
    private val channel = MethodChannel(messenger, "clear_download/mobile_browser/$viewId")
    private val pages = mutableMapOf<Int, HistorySwipeWebView>()
    private var desktopSites = emptySet<String>()
    private val adFilterState = lazy { WebAdFilter(context.applicationContext) }
    private val adFilter by adFilterState
    private val imageGalleryScript by lazy {
        context.assets.open("web_image_gallery.js").bufferedReader().use { it.readText().trim() }
    }
    private var selected: Int? = null
    private var videoVisible = true
    private val videoOverlay = WebVideoOverlay(surface) { action, video ->
        val id = selected ?: return@WebVideoOverlay
        val web = pages[id] ?: return@WebVideoOverlay
        val url = web.url
        fullscreen.runOutsideFullscreen(web) {
            if (selected == id && pages[id] === web && web.url == url) {
                channel.invokeMethod("videoAction", video + mapOf("id" to id, "action" to action))
            }
        }
    }

    init {
        channel.setMethodCallHandler(::handle)
    }

    override fun getView() = surface

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "desktopSites") {
            val sites = (call.arguments as List<*>).filterIsInstance<String>().toSet()
            if (sites != desktopSites) {
                desktopSites = sites
                refreshSelectedSiteMode()
            }
            result.success(null)
            return
        }
        val id = call.argument<Int>("id")
        if (id == null) {
            result.error("missing_tab", context.getString(R.string.this_browser_tab_no_longer_exists), null)
            return
        }
        val url = webAddress(call.argument<String>("url"))?.toString()
        when (call.method) {
            "select" -> {
                val existing = pages[id]
                if (existing != null) {
                    attach(id, existing)
                    val page = webAddress(existing.url)
                    if (page != null && applySiteMode(existing, page)) existing.reload()
                }
                else if (url != null) selectAndLoad(id, url)
                else {
                    dismissSelectedFullscreen()
                    captureSelectedPreview()
                    videoOverlay.attach(null)
                    selected = null
                    surface.removeAllViews()
                }
            }
            "navigate" -> if (url != null) selectAndLoad(id, url)
            "back" -> pages[id]?.takeIf { it.canGoBack() }?.navigateHistory(-1)
            "reload" -> pages[id]?.let { web ->
                val failedPage = web.failedPage
                if (failedPage != null) selectAndLoad(id, failedPage)
                else {
                    applySiteMode(web, webAddress(web.url))
                    web.reload()
                }
            }
            "desktopSiteKey" -> {
                val web = pages[id]
                val page = webAddress(web?.url)
                val site = desktopSiteKey(page)
                if (selected != id || web == null || page == null || site == null ||
                    site != desktopSiteKey(webAddress(url))) {
                    result.error("page_changed", context.getString(R.string.the_webpage_has_changed), null)
                    return
                }
                result.success(site)
                return
            }
            "adFilterState", "adFilterEnable", "adFilterSelect", "adFilterReset" -> {
                val web = pages[id]
                val page = webAddress(web?.url)
                val host = adHost(page)
                if (selected != id || web == null || page == null || host == null ||
                    host != adHost(webAddress(url))) {
                    result.error("page_changed", context.getString(R.string.the_webpage_has_changed), null)
                    return
                }
                when (call.method) {
                    "adFilterState" -> {
                        result.success(adFilter.state(host))
                        return
                    }
                    "adFilterEnable" -> adFilter.setEnabled(web, host, call.argument<Boolean>("enabled") == true)
                    "adFilterSelect" -> adFilter.beginSelection(web, page)
                    "adFilterReset" -> adFilter.resetSelection(host)
                }
            }
            "preview" -> if (selected == id) captureSelectedPreview()
            "viewImage" -> if (selected == id) {
                val source = galleryImageSource(call.argument<String>("url"))
                if (source != null) pages[id]?.let { openImageGallery(id, it, source) }
            }
            "readGalleryImage" -> {
                val source = call.argument<String>("url")
                val web = pages[id]
                val document = call.argument<String>("document")
                if (selected != id || web == null || document == null || document != web.imageGalleryToken ||
                    source == null || !pageImageReference.matches(source)) {
                    result.error("image_unavailable", null, null)
                } else {
                    readGalleryImage(id, web, document, source, result)
                }
                return
            }
            "videoVisibility" -> {
                videoVisible = call.argument<Boolean>("enabled") == true
                if (!videoVisible) dismissSelectedFullscreen()
                videoOverlay.setEnabled(videoVisible)
            }
            "pauseVideo" -> if (selected == id && url != null) pages[id]?.let { videoOverlay.pause(it, url) }
            "close" -> {
                if (selected == id) {
                    dismissSelectedFullscreen()
                    videoOverlay.attach(null)
                    selected = null
                    surface.removeAllViews()
                }
                pages.remove(id)?.let { web ->
                    adFilter.close(web)
                    web.destroy()
                }
            }
            else -> {
                result.notImplemented()
                return
            }
        }
        result.success(null)
    }

    private fun selectAndLoad(id: Int, url: String) {
        val web = pages.getOrPut(id) { createWebView(id) }
        val target = Uri.parse(url)
        val current = webAddress(web.url)
        val changesFragment = web.loadingPage == null && web.failedPage == null && current != null &&
            current.fragment != target.fragment &&
            current.buildUpon().fragment(null).build() == target.buildUpon().fragment(null).build()
        attach(id, web)
        applySiteMode(web, target)
        web.adPage = target
        if (changesFragment) publishState(id, web, url, web.progress)
        else beginPage(id, web, url)
        web.loadUrl(url)
    }

    private fun applySiteMode(web: HistorySwipeWebView, uri: Uri?): Boolean =
        web.desktopMode.apply(preferredDesktopSite(uri))

    private fun preferredDesktopSite(uri: Uri?): String? =
        desktopSiteKey(uri)?.takeIf(desktopSites::contains)

    private fun refreshSelectedSiteMode() {
        val id = selected ?: return
        val web = pages[id] ?: return
        val page = webAddress(web.url) ?: return
        if (web.desktopMode.site == preferredDesktopSite(page)) return
        if (web.progress < 100) web.stopLoading()
        if (applySiteMode(web, page)) {
            publishState(id, web, page.toString(), 0)
            web.reload()
        } else {
            publishState(id, web, page.toString(), web.progress)
        }
    }

    private fun attach(id: Int, web: WebView) {
        if (selected != id) {
            dismissSelectedFullscreen()
            captureSelectedPreview()
            surface.removeAllViews()
            surface.addView(web, FrameLayout.LayoutParams(-1, -1))
            selected = id
            videoOverlay.attach(web)
        }
    }

    private fun dismissSelectedFullscreen() {
        val id = selected ?: return
        pages[id]?.let { fullscreen.close(it) }
    }

    private fun captureSelectedPreview() {
        val id = selected ?: return
        val web = pages[id] ?: return
        val url = webAddress(web.url)?.toString() ?: return
        if (web.width == 0 || web.height == 0 || web.progress < 30) return
        val scale = minOf(1f, 420f / web.width, 760f / web.height)
        val bitmap = Bitmap.createBitmap(
            (web.width * scale).roundToInt().coerceAtLeast(1),
            (web.height * scale).roundToInt().coerceAtLeast(1),
            Bitmap.Config.ARGB_8888,
        )
        try {
            val canvas = Canvas(bitmap)
            canvas.drawColor(Color.WHITE)
            canvas.scale(scale, scale)
            web.draw(canvas)
            val bytes = ByteArrayOutputStream()
            if (bitmap.compress(Bitmap.CompressFormat.JPEG, 78, bytes)) {
                channel.invokeMethod("pagePreview", mapOf(
                    "id" to id, "url" to url, "bytes" to bytes.toByteArray(),
                ))
            }
        } catch (_: RuntimeException) {
            // The WebView may not have a drawable frame while a page is loading.
        } finally {
            bitmap.recycle()
        }
    }

    private fun createWebView(id: Int) = HistorySwipeWebView(context).apply {
        setBackgroundColor(Color.WHITE)
        beforeHistoryNavigation = { applySiteMode(this, webAddress(it)) }
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.allowFileAccess = false
        settings.allowContentAccess = false
        settings.builtInZoomControls = true
        settings.displayZoomControls = false
        adFilter.attach(this) { url ->
            if (selected == id) channel.invokeMethod("adElementHidden", mapOf("id" to id, "url" to url))
        }
        videoOverlay.prepare(this)
        setOnScrollChangeListener { _, _, _, _, _ -> videoOverlay.scrolled(this) }
        webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? =
                adFilter.intercept(request, (view as HistorySwipeWebView).adPage)

            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                val target = request.url
                if (target.scheme == "lightly-image-viewer") {
                    val web = view as HistorySwipeWebView
                    if (target.host == "open" && request.isForMainFrame && request.hasGesture() &&
                        selected == id && pages[id] === web && web.imageGalleryToken != null &&
                        target.lastPathSegment == web.imageGalleryToken) {
                        val source = galleryImageSource(target.getQueryParameter("src")?.takeIf { it.length <= 16_384 })
                        if (source != null) openImageGallery(id, web, source)
                    }
                    return true
                }
                if (target.scheme == "lightly-image-download") {
                    val web = view as HistorySwipeWebView
                    val page = webAddress(web.url)
                    if (request.isForMainFrame && request.hasGesture() && selected == id &&
                        pages[id] === web && isBaijiahao(page) &&
                        web.imageDownloadToken != null && target.lastPathSegment == web.imageDownloadToken) {
                        val source = webAddress(target.getQueryParameter("src")?.takeIf { it.length <= 16_384 })
                        if (isBaijiahaoImage(source)) {
                            publishImageAction("imageDownload", id, web, requireNotNull(source))
                        }
                    }
                    return true
                }
                if (request.isForMainFrame && request.hasGesture() && target.scheme == "magnet") {
                    channel.invokeMethod("download", mapOf(
                        "id" to id, "url" to target.toString(), "page" to view.url,
                    ))
                }
                val address = webAddress(target.toString())
                if (request.isForMainFrame && address != null) {
                    val web = view as HistorySwipeWebView
                    val desktopChanges = (web.desktopMode.site != null) !=
                        (preferredDesktopSite(address) != null)
                    if (desktopChanges && request.method.equals("GET", ignoreCase = true)) {
                        // Cancel the pending navigation before updating the user agent.
                        // WebView can otherwise restart the page that is still visible.
                        val headers: Map<String, String>? = request.requestHeaders
                        val referrer = headers?.entries
                            ?.firstOrNull { it.key.equals("Referer", ignoreCase = true) }?.value
                        web.post {
                            if (pages[id] !== web) return@post
                            web.stopLoading()
                            web.adPage = address
                            applySiteMode(web, address)
                            beginPage(id, web, address.toString())
                            if (referrer == null) web.loadUrl(address.toString())
                            else web.loadUrl(address.toString(), mapOf("Referer" to referrer))
                        }
                        return true
                    }
                    web.adPage = address
                    applySiteMode(web, address)
                }
                return address == null
            }

            override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                fullscreen.close(view)
                val web = view as HistorySwipeWebView
                web.imageDownloadToken = null
                web.imageGalleryToken = null
                val address = webAddress(url)
                web.adPage = address
                applySiteMode(web, address)
                adFilter.started(view)
                videoOverlay.navigationStarted(view)
                if (url != null && address != null) beginPage(id, web, url)
            }

            override fun onPageCommitVisible(view: WebView, url: String?) {
                val web = view as HistorySwipeWebView
                adFilter.applyRules(view, url)
                videoOverlay.navigationReady(view)
                if (web.isCurrentPage(url)) installImageGallery(web)
                if (web.loadingPage != null && web.isCurrentPage(url)) {
                    web.loadingPage = null
                    publishState(id, web, url, web.progress)
                }
            }

            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                if (!request.isForMainFrame) return
                val web = view as HistorySwipeWebView
                val failed = request.url.toString()
                if (webAddress(failed) == null || (failed != web.loadingPage && !web.isCurrentPage(failed))) return
                web.loadingPage = null
                web.failedPage = failed
                publishState(id, web, failed, 100)
            }

            override fun onPageFinished(view: WebView, url: String?) {
                val web = view as HistorySwipeWebView
                if (!web.isCurrentPage(url) || web.failedPage != null) return
                web.loadingPage = null
                adFilter.applyRules(view, url)
                videoOverlay.navigationReady(view)
                installImageGallery(web)
                if (isBaijiahao(webAddress(url))) installBaijiahaoImageDownload(web)
                desktopMode.finishPage()
                publishState(id, view, url, 100, visited = true)
            }

            override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
                val web = view as HistorySwipeWebView
                val page = webAddress(url)
                if (page != null && url == web.url && page != web.adPage) {
                    web.adPage = page
                    adFilter.applyRules(web, url)
                }
                publishState(id, view, url, view.progress)
            }
        }
        webChromeClient = object : WebChromeClient() {
            override fun onShowCustomView(view: View, callback: CustomViewCallback) {
                val web = this@apply
                if (!videoVisible || selected != id || pages[id] !== web) {
                    callback.onCustomViewHidden()
                    return
                }
                fullscreen.show(web, view, callback, videoOverlay)
            }

            override fun onHideCustomView() {
                fullscreen.close(this@apply, notifyPage = false)
            }

            override fun onProgressChanged(view: WebView, newProgress: Int) {
                publishState(id, view, view.url, newProgress)
            }

            override fun onReceivedTitle(view: WebView, title: String?) {
                publishState(id, view, view.url, view.progress)
            }

            override fun onReceivedIcon(view: WebView, icon: Bitmap) {
                val url = webAddress(view.url)?.toString() ?: return
                if (pages[id] !== view) return
                val scale = 48f / maxOf(icon.width, icon.height)
                val thumbnail = if (scale < 1f) Bitmap.createScaledBitmap(
                    icon,
                    (icon.width * scale).roundToInt().coerceAtLeast(1),
                    (icon.height * scale).roundToInt().coerceAtLeast(1),
                    true,
                ) else icon
                val bytes = ByteArrayOutputStream()
                val encoded = thumbnail.compress(Bitmap.CompressFormat.PNG, 100, bytes)
                if (thumbnail !== icon) thumbnail.recycle()
                if (encoded) channel.invokeMethod("pageIcon", mapOf(
                    "id" to id, "url" to url, "bytes" to bytes.toByteArray(),
                ))
            }
        }
        setDownloadListener { link, userAgent, disposition, mime, _ ->
            if (webAddress(link) != null && pages[id] === this) {
                loadingPage = null
                failedPage = null
                channel.invokeMethod("download", mapOf(
                    "id" to id,
                    "url" to link,
                    "filename" to URLUtil.guessFileName(link, disposition, mime),
                    "page" to url,
                    "userAgent" to userAgent,
                    "mimeType" to mime,
                ))
            }
        }
        setOnLongClickListener {
            if (selected != id || pages[id] !== this) return@setOnLongClickListener false
            val hit = hitTestResult
            when (hit.type) {
                WebView.HitTestResult.IMAGE_TYPE -> showImageOptions(id, this, hit.extra)
                WebView.HitTestResult.SRC_IMAGE_ANCHOR_TYPE -> {
                    val page = url
                    val response = Handler(Looper.getMainLooper()) { message ->
                        if (selected == id && pages[id] === this && url == page) {
                            val link = webAddress(message.data.getString("url"))?.toString()
                            if (!showImageOptions(id, this, message.data.getString("src"), link) && link != null) {
                                channel.invokeMethod("linkOptions", mapOf("id" to id, "url" to link))
                            }
                        }
                        true
                    }
                    requestFocusNodeHref(response.obtainMessage())
                    true
                }
                WebView.HitTestResult.SRC_ANCHOR_TYPE -> {
                    val link = webAddress(hit.extra)?.toString() ?: return@setOnLongClickListener false
                    channel.invokeMethod("linkOptions", mapOf("id" to id, "url" to link))
                    true
                }
                else -> false
            }
        }
    }

    private fun showImageOptions(id: Int, web: WebView, source: String?, link: String? = null): Boolean {
        val image = webAddress(source)
        if (image != null) {
            publishImageAction("imageOptions", id, web, image, link)
            return true
        }
        if (web !is HistorySwipeWebView || source?.startsWith("data:", ignoreCase = true) != true) return false
        val document = web.imageGalleryToken ?: return false
        val script = "window.__lightlyImageGallery && window.__lightlyImageGallery.touchedSource()"
        web.evaluateJavascript(script) { value ->
            if (selected != id || pages[id] !== web || web.imageGalleryToken != document) return@evaluateJavascript
            val reference = value?.let { runCatching { JSONTokener(it).nextValue() as? String }.getOrNull() }
            if (reference != null && pageImageReference.matches(reference)) {
                publishImageAction("imageOptions", id, web, Uri.parse(reference), link, document)
            }
        }
        return true
    }

    private fun publishImageAction(
        action: String, id: Int, web: WebView, image: Uri, link: String? = null, document: String? = null,
    ) {
        val filename = image.lastPathSegment?.takeIf { it.substringAfterLast('.', "").isNotEmpty() }
        channel.invokeMethod(action, mapOf(
            "id" to id,
            "url" to image.toString(),
            "filename" to filename,
            "page" to web.url,
            "link" to link,
            "document" to document,
            "userAgent" to web.settings.userAgentString,
        ))
    }

    private fun isBaijiahao(page: Uri?) =
        page?.scheme == "https" && page.host == "baijiahao.baidu.com" && page.port in listOf(-1, 443)

    private fun isBaijiahaoImage(image: Uri?) =
        image?.scheme == "https" && image.port in listOf(-1, 443) &&
            (image.host?.matches(Regex("""pics\d+\.baidu\.com""")) == true || image.host == "pic.rmb.bdstatic.com")

    private fun installImageGallery(web: HistorySwipeWebView) {
        val page = webAddress(web.url) ?: return
        if (web.imageGalleryToken != null) return
        val token = UUID.randomUUID().toString()
        web.imageGalleryToken = token
        web.evaluateJavascript("$imageGalleryScript(${JSONObject.quote(token)}, ${isBaijiahao(page)})", null)
    }

    private fun openImageGallery(id: Int, web: HistorySwipeWebView, source: String) {
        val page = webAddress(web.url)?.toString() ?: return
        installImageGallery(web)
        val document = web.imageGalleryToken
        val script = "window.__lightlyImageGallery && window.__lightlyImageGallery.collect(${JSONObject.quote(source)})"
        web.evaluateJavascript(script) { value ->
            if (selected != id || pages[id] !== web || web.url != page ||
                web.imageGalleryToken != document) return@evaluateJavascript
            val candidates = value?.takeIf { it.length <= 524_288 }
                ?.let { runCatching { JSONArray(it) }.getOrNull() }
            val images = buildList<String> {
                if (candidates != null) {
                    for (index in 0 until minOf(candidates.length(), 192)) {
                        val image = candidates.optString(index).takeIf { it.length <= 16_384 }
                        galleryImageSource(image)?.let(::add)
                    }
                }
            }.distinct()
            channel.invokeMethod("imageGallery", mapOf(
                "id" to id,
                "url" to source,
                "page" to page,
                "images" to if (source in images) images else listOf(source),
                "document" to document,
                "userAgent" to web.settings.userAgentString,
            ))
        }
    }

    private fun readGalleryImage(
        id: Int,
        web: HistorySwipeWebView,
        document: String,
        source: String,
        result: MethodChannel.Result,
    ) {
        val reader = "window.__lightlyImageGallery && window.__lightlyImageGallery.read"
        val reference = JSONObject.quote(source)
        fun valid() = selected == id && pages[id] === web && web.imageGalleryToken == document
        fun fail() = result.error("image_unavailable", null, null)
        web.evaluateJavascript("$reader($reference, -1, 0)") { value ->
            val length = value?.toIntOrNull()
            if (!valid() || length == null || length !in 4..(BrowserPhotoAlbum.MAX_PAGE_IMAGE_BYTES / 3 * 4)) {
                fail()
                return@evaluateJavascript
            }
            val bytes = ByteArrayOutputStream(length / 4 * 3)
            fun readChunk(offset: Int) {
                val count = minOf(98_304, length - offset)
                web.evaluateJavascript("$reader($reference, $offset, $count)") chunkResponse@ { raw ->
                    val chunk = raw?.let {
                        runCatching { JSONTokener(it).nextValue() as? String }.getOrNull()
                    }
                    if (!valid() || chunk == null || chunk.length != count) {
                        fail()
                        return@chunkResponse
                    }
                    val decoded = runCatching { Base64.decode(chunk, Base64.DEFAULT) }.getOrNull()
                    if (decoded == null) {
                        fail()
                        return@chunkResponse
                    }
                    bytes.write(decoded)
                    if (offset + count < length) readChunk(offset + count)
                    else result.success(bytes.toByteArray())
                }
            }
            readChunk(0)
        }
    }

    private fun installBaijiahaoImageDownload(web: HistorySwipeWebView) {
        if (web.imageDownloadToken != null) return
        val token = UUID.randomUUID().toString()
        web.imageDownloadToken = token
        web.evaluateJavascript(
            """
            (() => {
                if (location.origin !== 'https://baijiahao.baidu.com') return;
                document.addEventListener('click', event => {
                    if (!event.isTrusted || !(event.target instanceof Element)) return;
                    const button = event.target.closest('[class*="menu-icon-spot_"]');
                    if (!button?.querySelector('[class*="download-icon_"]') &&
                        !event.target.closest('[class*="download-icon_"]')) return;
                    const viewer = button?.closest('[class*="image-viewer-container_"]');
                    const image = viewer?.querySelector('.swiper-slide-active img[class*="image-viewer-wrapper-item-image_"]');
                    if (!image?.src) return;
                    const source = new URL(image.currentSrc || image.src);
                    if (source.protocol !== 'https:' ||
                        !(/^pics\d+\.baidu\.com$/.test(source.hostname) ||
                          source.hostname === 'pic.rmb.bdstatic.com')) return;
                    event.preventDefault();
                    event.stopImmediatePropagation();
                    location.href = 'lightly-image-download://baijiahao/$token?src=' + encodeURIComponent(source.href);
                }, true);
            })()
            """.trimIndent(), null,
        )
    }

    private fun beginPage(id: Int, web: HistorySwipeWebView, url: String) {
        web.loadingPage = url
        web.failedPage = null
        publishState(id, web, url, 0)
    }

    private fun publishState(id: Int, web: WebView, url: String?, progress: Int, visited: Boolean = false) {
        val page = pages[id] ?: return
        val currentUrl = page.failedPage ?: page.loadingPage ?: url
        if (page !== web || webAddress(currentUrl) == null) return
        page.updateForwardGestureRegion()
        channel.invokeMethod("page", mapOf(
            "id" to id,
            "url" to currentUrl,
            "title" to web.title.takeIf { currentUrl == web.url && page.failedPage == null },
            "progress" to if (page.failedPage != null) 100 else progress,
            "waitingForPage" to (page.loadingPage != null),
            "loadFailed" to (page.failedPage != null),
            "back" to web.canGoBack(),
            "visited" to visited,
            "desktopSite" to (page.desktopMode.site != null),
        ))
    }

    override fun dispose() {
        channel.setMethodCallHandler(null)
        dismissSelectedFullscreen()
        videoOverlay.attach(null)
        surface.removeAllViews()
        val closing = pages.values.toList()
        pages.clear()
        if (adFilterState.isInitialized()) adFilter.dispose()
        closing.forEach(WebView::destroy)
    }
}

private class HistorySwipeWebView(context: Context) : WebView(context) {
    val desktopMode = WebDesktopMode(this)
    var loadingPage: String? = null
    var failedPage: String? = null
    var imageDownloadToken: String? = null
    var imageGalleryToken: String? = null
    var beforeHistoryNavigation: ((String) -> Unit)? = null
    @Volatile var adPage: Uri? = null
    private val density = resources.displayMetrics.density
    private val edgeWidth = (48 * density).roundToInt()
    private val swipeDistance = 64 * density
    private val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
    private var downX = 0f
    private var downY = 0f
    private var historyStep = 0
    private var claimedSwipe = false

    fun isCurrentPage(callbackUrl: String?): Boolean {
        val pending = loadingPage
        // Android reports the original request separately for a redirected page.
        return callbackUrl != null && callbackUrl == url &&
            (pending == null || pending == callbackUrl || pending == originalUrl)
    }

    fun navigateHistory(step: Int) {
        val history = copyBackForwardList()
        val destination = history.getItemAtIndex(history.currentIndex + step)?.url ?: return
        beforeHistoryNavigation?.invoke(destination)
        goBackOrForward(step)
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = event.x
                downY = event.y
                claimedSwipe = false
                historyStep = when {
                    downX <= edgeWidth && canGoBack() -> -1
                    downX >= width - edgeWidth && canGoForward() -> 1
                    else -> 0
                }
            }
            MotionEvent.ACTION_MOVE -> if (historyStep != 0 && !claimedSwipe) {
                val inward = (downX - event.x) * historyStep
                val vertical = abs(event.y - downY)
                if (inward < -touchSlop || (vertical > touchSlop && vertical >= inward)) {
                    historyStep = 0
                } else if (inward >= 2 * touchSlop && inward >= 1.5f * vertical) {
                    claimedSwipe = true
                    // Cancel the WebView's own interaction once the horizontal edge drag is clear.
                    val cancel = MotionEvent.obtain(event)
                    cancel.action = MotionEvent.ACTION_CANCEL
                    super.dispatchTouchEvent(cancel)
                    cancel.recycle()
                }
            }
            MotionEvent.ACTION_POINTER_DOWN -> historyStep = 0
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                val step = historyStep
                historyStep = 0
                if (claimedSwipe) {
                    claimedSwipe = false
                    val inward = (downX - event.x) * step
                    if (event.actionMasked == MotionEvent.ACTION_UP &&
                        inward >= swipeDistance && inward >= 1.5f * abs(event.y - downY) &&
                        canGoBackOrForward(step)
                    ) {
                        navigateHistory(step)
                    }
                    return true
                }
            }
        }
        return claimedSwipe || super.dispatchTouchEvent(event)
    }

    override fun onSizeChanged(width: Int, height: Int, oldWidth: Int, oldHeight: Int) {
        super.onSizeChanged(width, height, oldWidth, oldHeight)
        updateForwardGestureRegion()
    }

    fun updateForwardGestureRegion() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
        // Android uses both edges for Back. Give the middle of the right edge
        // to the browser only while there is a forward page.
        val regions = if (canGoForward() && width > 0 && height > 0) {
            val regionHeight = minOf(height, (192 * density).roundToInt())
            val top = (height - regionHeight) / 2
            listOf(Rect(maxOf(0, width - edgeWidth), top, width, top + regionHeight))
        } else {
            emptyList()
        }
        if (systemGestureExclusionRects != regions) systemGestureExclusionRects = regions
    }
}
