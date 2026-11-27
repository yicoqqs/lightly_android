package io.lightlyapp.browser

import android.app.Activity
import android.app.Dialog
import android.content.res.ColorStateList
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.Typeface
import android.net.Uri
import android.os.Build
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.webkit.CookieManager
import android.webkit.PermissionRequest
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.core.graphics.Insets
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec
import kotlin.math.roundToInt

internal class QuarkLogin(private val activity: Activity, private val isUc: Boolean = false) {
    private val provider = if (isUc) "uc" else "quark"
    private val label: String
        get() = activity.getString(if (isUc) R.string.uc_drive else R.string.quark_drive)
    private val origin = if (isUc) "https://drive.uc.cn" else "https://pan.quark.cn"
    private val loginUrl = if (isUc) "$origin/" else "$origin/?fr=pc&platform=pc"
    private val accountFile = AtomicFile(File(activity.noBackupFilesDir, "$provider-account.bin"))
    private val alias = "clear-download.$provider-account"
    private var dialog: Dialog? = null
    private var uc: QuarkLogin? = null

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        val ucMethod = when (call.method) {
            "openUc" -> "open"
            "readUcAccount" -> "readSyncAccount"
            "saveUcAccount" -> "save"
            "clearUcAccount" -> "clear"
            else -> null
        }
        if (!isUc && ucMethod != null) {
            val handler = uc ?: QuarkLogin(activity, isUc = true).also { uc = it }
            handler.handle(MethodCall(ucMethod, call.arguments), result)
            return
        }
        if (call.method == "open") {
            open(result)
            return
        }
        try {
            when (call.method) {
                "account" -> result.success(readAccount()?.getString("name"))
                "previewCookie" -> result.success(readAccount()?.getString("cookie"))
                "readSyncAccount" -> result.success(syncAccount())
                "replaceSyncAccount" -> {
                    val expected = call.argument<Map<String, String>>("expected")
                    val next = call.argument<Map<String, String>>("next")
                    if (syncAccount() != expected) {
                        result.success(false)
                    } else {
                        if (next == null) clearAccount()
                        else saveAccount(next.getValue("nickname"), next.getValue("cookie"))
                        result.success(true)
                    }
                }
                "save" -> {
                    val name = requireNotNull(call.argument<String>("name"))
                    val cookie = requireNotNull(call.argument<String>("cookie"))
                    saveAccount(name, cookie)
                    result.success(null)
                }
                "clear" -> {
                    clearAccount()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (_: Exception) {
            result.error("account_storage_failed", activity.getString(R.string.cloud_session_access_failed, label), null)
        }
    }

    fun close() {
        dialog?.dismiss()
        uc?.close()
    }

    private fun syncAccount() = readAccount()?.let {
        mapOf("nickname" to it.getString("name"), "cookie" to it.getString("cookie"))
    }

    private fun saveAccount(name: String, cookie: String) {
        require(name.isNotBlank() && cookie.isNotBlank() && cookie.length <= 16384)
        writeAccount(JSONObject().put("name", name).put("cookie", cookie))
        markAccountChange()
    }

    private fun clearAccount() {
        accountFile.delete()
        keyStore().deleteEntry(alias)
        markAccountChange()
    }

    private fun markAccountChange() {
        if (isUc) return
        runCatching { File(activity.filesDir, "quark-session-changed").writeText(System.nanoTime().toString()) }
    }

    private fun open(result: MethodChannel.Result) {
        if (dialog != null) {
            result.error("already_open", null, null)
            return
        }
        val web: WebView
        val cookies: CookieManager
        try {
            if (Build.VERSION.SDK_INT >= 26 && WebView.getCurrentWebViewPackage() == null) {
                result.error("runtime_unavailable", null, null)
                return
            }
            cookies = CookieManager.getInstance()
            web = WebView(activity)
        } catch (_: RuntimeException) {
            result.error("runtime_unavailable", null, null)
            return
        }

        val window = Dialog(activity, android.R.style.Theme_Material_Light_NoActionBar)
        dialog = window
        val page = LoginPage(activity, label, web) { window.dismiss() }
        window.setContentView(page)
        window.window?.let { native ->
            WindowCompat.setDecorFitsSystemWindows(native, false)
            native.addFlags(WindowManager.LayoutParams.FLAG_HARDWARE_ACCELERATED)
            native.setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
            WindowCompat.getInsetsController(native, native.decorView).apply {
                isAppearanceLightStatusBars = true
                isAppearanceLightNavigationBars = true
            }
        }
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW
        }
        val desktopMode = if (isUc) null else WebDesktopMode(web).apply {
            apply("pan.quark.cn")
        }
        cookies.setAcceptThirdPartyCookies(web, true)
        var waiting = false
        var loadingUrl: String? = null
        val timeout = Runnable {
            waiting = false
            web.stopLoading()
            page.showFailure(activity.getString(R.string.the_sign_in_page_timed_out))
        }
        fun startLoading(url: String) {
            waiting = true
            loadingUrl = url
            page.showLoading()
            web.removeCallbacks(timeout)
            web.postDelayed(timeout, 25_000)
        }
        fun fail(message: String) {
            waiting = false
            web.removeCallbacks(timeout)
            page.showFailure(message)
        }
        fun showPage(url: String?) {
            if (!waiting || url == null || url != web.url || !allowed(Uri.parse(url))) return
            waiting = false
            web.removeCallbacks(timeout)
            page.showWebPage()
        }
        fun loadLogin() {
            startLoading(loginUrl)
            web.loadUrl(loginUrl)
        }
        page.retry.setOnClickListener { loadLogin() }
        web.webViewClient = object : WebViewClient() {
            override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
                if (!request.isForMainFrame || allowed(request.url)) return false
                if (waiting) fail(activity.getString(R.string.could_not_open_the_sign_in))
                return true
            }

            override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
                if (url != null && allowed(Uri.parse(url))) startLoading(url)
            }

            override fun onPageCommitVisible(view: WebView, url: String?) = showPage(url)

            override fun onPageFinished(view: WebView, url: String?) {
                if (url == view.url) desktopMode?.finishPage()
                showPage(url)
            }

            override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
                val url = request.url.toString()
                if (request.isForMainFrame && (url == loadingUrl || url == view.url)) {
                    fail(activity.getString(R.string.could_not_load_the_sign_in))
                }
            }

            override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
                val url = request.url.toString()
                if (request.isForMainFrame && (url == loadingUrl || url == view.url)) {
                    fail(activity.getString(R.string.sign_in_page_http_error, response.statusCode))
                }
            }
        }
        web.webChromeClient = object : WebChromeClient() {
            override fun onPermissionRequest(request: PermissionRequest) = request.deny()
        }
        var selected: String? = null
        val poll = object : Runnable {
            override fun run() {
                if (!window.isShowing) return
                val cookie = cookies.getCookie("$origin/account/info")
                val fields = cookie.orEmpty().split(';')
                    .map { it.trim() }
                    .filter { it.substringAfter('=', "").isNotEmpty() }
                    .map { it.substringBefore('=') }
                if (cookie != null && "__pus" in fields && "__puus" in fields) {
                    selected = cookie
                    window.dismiss()
                    return
                }
                web.postDelayed(this, 1000)
            }
        }
        window.setOnDismissListener {
            web.removeCallbacks(timeout)
            web.removeCallbacks(poll)
            web.stopLoading()
            page.removeWebView()
            web.destroy()
            cookies.flush()
            if (dialog === window) dialog = null
            result.success(selected)
        }
        window.show()
        window.window?.setLayout(-1, -1)
        ViewCompat.requestApplyInsets(page)
        loadLogin()
        web.post(poll)
    }

    private fun allowed(uri: Uri): Boolean {
        val host = uri.host?.lowercase() ?: return false
        val domains = if (isUc) listOf("uc.cn") else listOf("quark.cn", "uc.cn")
        return uri.scheme == "https" && domains.any { host == it || host.endsWith(".$it") }
    }

    private fun keyStore(): KeyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }

    private fun key(create: Boolean): SecretKey {
        val existing = keyStore().getKey(alias, null) as? SecretKey
        if (existing != null) return existing
        check(create)
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build())
            generateKey()
        }
    }

    private fun writeAccount(account: JSONObject) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key(create = true))
        val encrypted = cipher.doFinal(account.toString().toByteArray(Charsets.UTF_8))
        val stream = accountFile.startWrite()
        try {
            stream.write(cipher.iv.size)
            stream.write(cipher.iv)
            stream.write(encrypted)
            accountFile.finishWrite(stream)
        } catch (error: Exception) {
            accountFile.failWrite(stream)
            throw error
        }
    }

    private fun readAccount(): JSONObject? {
        if (!accountFile.baseFile.exists()) return null
        val blob = accountFile.readFully()
        require(blob.size > 29 && blob[0].toInt() == 12)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key(create = false), GCMParameterSpec(128, blob.copyOfRange(1, 13)))
        return JSONObject(cipher.doFinal(blob, 13, blob.size - 13).toString(Charsets.UTF_8))
    }
}

private class LoginPage(activity: Activity, private val label: String, private val web: WebView, onCancel: () -> Unit) :
    LinearLayout(activity) {
    private val surface = 0xFFFFFCF9.toInt()
    private val ink = 0xFF322724.toInt()
    private val accent = 0xFFB92330.toInt()
    private val progress = ProgressBar(activity).apply {
        indeterminateTintList = ColorStateList.valueOf(accent)
    }
    private val message = TextView(activity).apply {
        gravity = Gravity.CENTER
        textSize = 16f
        setTextColor(ink)
        accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
    }
    val retry = textButton(context.getString(R.string.reload))
    private val status = LinearLayout(activity).apply {
        orientation = VERTICAL
        gravity = Gravity.CENTER
        isClickable = true
        setBackgroundColor(surface)
        setPadding(dp(24), dp(16), dp(24), dp(16))
        addView(progress, LayoutParams(dp(36), dp(36)))
        addView(message, LayoutParams(-1, -2).apply { topMargin = dp(12) })
        addView(retry, LayoutParams(-2, -2).apply { topMargin = dp(8) })
    }
    private val body = FrameLayout(activity).apply {
        web.setBackgroundColor(Color.WHITE)
        addView(web, FrameLayout.LayoutParams(-1, -1))
        addView(status, FrameLayout.LayoutParams(-1, -1))
    }

    init {
        orientation = VERTICAL
        setBackgroundColor(surface)
        val safeAreas = WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()
        val ime = WindowInsetsCompat.Type.ime()
        ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
            val safe = insets.getInsets(safeAreas or ime)
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            WindowInsetsCompat.Builder(insets).setInsets(safeAreas or ime, Insets.NONE).build()
        }
        addView(LinearLayout(activity).apply {
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = dp(56)
            setPadding(dp(16), dp(4), dp(8), dp(4))
            addView(TextView(activity).apply {
                text = context.getString(R.string.sign_in_to_provider, label)
                textSize = 19f
                typeface = Typeface.DEFAULT_BOLD
                setTextColor(ink)
            }, LayoutParams(0, -2, 1f))
            addView(textButton(context.getString(R.string.cancel)).apply { setOnClickListener { onCancel() } })
        }, LayoutParams(-1, -2))
        addView(body, LayoutParams(-1, 0, 1f))
        showLoading()
    }

    fun showLoading() {
        status.visibility = VISIBLE
        progress.visibility = VISIBLE
        retry.visibility = GONE
        message.text = context.getString(R.string.opening_provider_sign_in, label)
    }

    fun showFailure(reason: String) {
        status.visibility = VISIBLE
        progress.visibility = GONE
        retry.visibility = VISIBLE
        message.text = reason
    }

    fun showWebPage() { status.visibility = GONE }

    fun removeWebView() { body.removeView(web) }

    private fun textButton(label: String) = Button(context, null, android.R.attr.borderlessButtonStyle).apply {
        text = label
        setTextColor(accent)
        minHeight = dp(48)
    }

    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
}
