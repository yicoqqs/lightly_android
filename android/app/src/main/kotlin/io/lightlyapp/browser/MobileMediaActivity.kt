package io.lightlyapp.browser

import android.app.Activity
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.net.Uri
import android.os.Bundle
import android.view.Gravity
import android.view.ViewGroup
import android.widget.Button
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

class MobileMediaActivity : Activity() {
    companion object {
        internal var playlistChannel: MethodChannel? = null
    }

    private var video: FullscreenVideoPlayer? = null
    private var castRequested = false
    private val pdfWorker = Executors.newSingleThreadExecutor()
    private var renderer: PdfRenderer? = null
    private var pageIndex = 0
    private var pageCount = 0
    private var pageBitmap: Bitmap? = null
    private lateinit var image: ImageView
    private lateinit var pageLabel: TextView
    private lateinit var previous: Button
    private lateinit var next: Button

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        val uri = intent.data
        if (uri == null) {
            finish()
            return
        }
        if (intent.type == "application/pdf") {
            openPdf(uri)
        } else {
            val onCast: (() -> Unit)? = if (intent.getBooleanExtra("canCast", false)) {
                {
                    castRequested = true
                    finish()
                }
            } else null
            video = FullscreenVideoPlayer(this, uri, state, onCast)
        }
    }

    private fun openPdf(uri: Uri) {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.rgb(255, 248, 242))
            if (android.os.Build.VERSION.SDK_INT >= 35) fitsSystemWindows = true
        }
        val toolbar = LinearLayout(this).apply {
            gravity = Gravity.CENTER_VERTICAL
            addView(Button(context).apply {
                text = getString(R.string.back)
                setOnClickListener { finish() }
            })
            addView(TextView(context).apply {
                text = intent.getStringExtra("title") ?: "PDF"
                textSize = 16f
                maxLines = 1
                ellipsize = android.text.TextUtils.TruncateAt.END
                setTextColor(Color.DKGRAY)
            }, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        }
        root.addView(toolbar)
        setContentView(root)

        image = ImageView(this).apply {
            adjustViewBounds = true
            scaleType = ImageView.ScaleType.FIT_CENTER
            setBackgroundColor(Color.WHITE)
        }
        root.addView(image, LinearLayout.LayoutParams(-1, 0, 1f))
        val pagination = LinearLayout(this).apply { gravity = Gravity.CENTER }
        previous = Button(this).apply {
            text = getString(R.string.previous_page)
            isEnabled = false
            setOnClickListener { showPdfPage(pageIndex - 1) }
        }
        next = Button(this).apply {
            text = getString(R.string.next_page)
            isEnabled = false
            setOnClickListener { showPdfPage(pageIndex + 1) }
        }
        pageLabel = TextView(this).apply { text = getString(R.string.opening_pdf); gravity = Gravity.CENTER }
        pagination.addView(previous)
        pagination.addView(pageLabel, LinearLayout.LayoutParams(0, -2, 1f))
        pagination.addView(next)
        root.addView(pagination)
        pdfWorker.execute {
            try {
                val descriptor = requireNotNull(contentResolver.openFileDescriptor(uri, "r"))
                renderer = try {
                    PdfRenderer(descriptor)
                } catch (error: Exception) {
                    descriptor.close()
                    throw error
                }
                val count = requireNotNull(renderer).pageCount
                runOnUiThread {
                    if (!isDestroyed && !isFinishing) {
                        pageCount = count
                        if (count > 0) showPdfPage(0) else pageLabel.text = getString(R.string.this_pdf_has_no_pages)
                    }
                }
            } catch (_: Exception) {
                runOnUiThread { if (!isDestroyed) pageLabel.text = getString(R.string.could_not_open_this_pdf) }
            }
        }
    }

    private fun showPdfPage(index: Int) {
        if (index !in 0 until pageCount) return
        previous.isEnabled = false
        next.isEnabled = false
        val viewWidth = image.width.takeIf { it > 0 } ?: resources.displayMetrics.widthPixels
        pdfWorker.execute {
            val bitmap = runCatching {
                requireNotNull(renderer).openPage(index).use { page ->
                    val scale = minOf(viewWidth.toFloat() / page.width, 2048f / maxOf(page.width, page.height))
                    Bitmap.createBitmap(
                        (page.width * scale).toInt().coerceAtLeast(1),
                        (page.height * scale).toInt().coerceAtLeast(1),
                        Bitmap.Config.ARGB_8888,
                    ).also {
                        it.eraseColor(Color.WHITE)
                        page.render(it, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    }
                }
            }.getOrNull()
            runOnUiThread {
                if (isDestroyed || isFinishing) bitmap?.recycle()
                else {
                    if (bitmap != null) {
                        image.setImageBitmap(bitmap)
                        pageBitmap?.recycle()
                        pageBitmap = bitmap
                        pageIndex = index
                    }
                    pageLabel.text = if (bitmap == null) getString(R.string.could_not_read_this_page) else "${pageIndex + 1} / $pageCount"
                    previous.isEnabled = pageIndex > 0
                    next.isEnabled = pageIndex + 1 < pageCount
                }
            }
        }
    }

    override fun onPause() {
        video?.pause()
        super.onPause()
    }

    override fun onResume() {
        super.onResume()
        video?.resume()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        video?.updateOrientation()
    }

    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) video?.hideSystemBars()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        video?.saveState(outState)
    }

    override fun finish() {
        val player = video
        val position = player?.resultPosition()
        if (player != null && position != null) {
            setResult(RESULT_OK, Intent()
                .putExtra("positionMs", position)
                .putExtra("playing", player.wasPlaying())
                .putExtra("cast", castRequested)
                .putExtra("source", player.localSource()))
        }
        super.finish()
    }

    @Deprecated("For devices using legacy back navigation")
    override fun onBackPressed() {
        if (video?.closePlaylist() != true) super.onBackPressed()
    }

    override fun onDestroy() {
        video?.release()
        if (::image.isInitialized) image.setImageDrawable(null)
        pageBitmap?.recycle()
        pdfWorker.execute { renderer?.close() }
        pdfWorker.shutdown()
        super.onDestroy()
    }
}
