package io.lightlyapp.browser

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.ColorStateList
import android.graphics.Color
import android.graphics.Rect
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.RippleDrawable
import android.os.Build
import android.os.Bundle
import android.view.Gravity
import android.view.View
import android.widget.Button
import android.widget.FrameLayout
import android.widget.ImageButton
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.graphics.ColorUtils
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import com.google.zxing.BarcodeFormat
import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.RGBLuminanceSource
import com.google.zxing.ReaderException
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader
import com.journeyapps.barcodescanner.BarcodeView
import com.journeyapps.barcodescanner.CameraPreview
import com.journeyapps.barcodescanner.DefaultDecoderFactory

class QrScanActivity : Activity() {
    companion object {
        const val RESULT_TEXT = "io.lightlyapp.browser.SCAN_TEXT"
        private const val CAMERA_PERMISSION = 1
        private const val PICK_PHOTO = 2
    }

    private val surface = 0xFFFFF8F2.toInt()
    private val ink = 0xFF322724.toInt()
    private val accent = 0xFFB92330.toInt()
    private val outline = 0xFFEADBD3.toInt()
    private lateinit var scanner: BarcodeView
    private lateinit var guide: QrScanGuide
    private lateinit var status: TextView
    private lateinit var album: Button
    private lateinit var camera: Button
    private var cameraAvailable = false
    private var cameraRequested = false
    private var permissionPending = false
    private var resumed = false
    private var previewing = false
    private var decodingPhoto = false
    private var photoReadFailed = false
    private var delivered = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        cameraAvailable = packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_ANY)
        // Virtual cameras on x86 devices can open a host-side source chooser.
        cameraRequested = savedInstanceState?.getBoolean("cameraRequested")
            ?: (cameraAvailable && !Build.SUPPORTED_ABIS.firstOrNull().orEmpty().startsWith("x86"))
        WindowCompat.setDecorFitsSystemWindows(window, false)
        window.statusBarColor = Color.TRANSPARENT
        window.navigationBarColor = if (Build.VERSION.SDK_INT >= 26) Color.TRANSPARENT else ink
        WindowCompat.getInsetsController(window, window.decorView).apply {
            isAppearanceLightStatusBars = true
            isAppearanceLightNavigationBars = true
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(surface)
        }
        ViewCompat.setOnApplyWindowInsetsListener(root) { view, insets ->
            val safe = insets.getInsets(
                WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout(),
            )
            view.setPadding(safe.left, safe.top, safe.right, safe.bottom)
            insets
        }
        root.addView(header(), LinearLayout.LayoutParams(-1, dp(58)))
        scanner = object : BarcodeView(this) {
            override fun calculateFramingRect(container: Rect, surface: Rect): Rect {
                val bounds = Rect(container)
                return if (bounds.intersect(surface)) qrScanFrame(bounds, dp(280))
                    else super.calculateFramingRect(container, surface)
            }
        }.apply {
            setUseTextureView(true)
            visibility = View.INVISIBLE
            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
            decoderFactory = DefaultDecoderFactory(listOf(BarcodeFormat.QR_CODE))
            addStateListener(object : CameraPreview.StateListener {
                override fun previewSized() = guide.invalidate()
                override fun previewStarted() {
                    if (!resumed || !previewing) return
                    guide.scanning = true
                    if (!photoReadFailed) status.text = getString(R.string.place_the_qr_code_in_the)
                    updateActions()
                }
                override fun previewStopped() {
                    guide.scanning = false
                }
                override fun cameraClosed() = Unit
                override fun cameraError(error: Exception) {
                    if (resumed && previewing) cameraUnavailable(getString(R.string.could_not_start_the_camera_select))
                }
            })
        }
        guide = QrScanGuide(this) { scanner.framingRect }
        val stage = FrameLayout(this).apply {
            background = GradientDrawable(
                GradientDrawable.Orientation.TL_BR,
                intArrayOf(0xFF40272A.toInt(), 0xFF241A19.toInt()),
            ).apply { cornerRadius = dp(24).toFloat() }
            clipToOutline = true
            addView(scanner, FrameLayout.LayoutParams(-1, -1))
            addView(guide, FrameLayout.LayoutParams(-1, -1))
        }
        root.addView(stage, LinearLayout.LayoutParams(-1, 0, 1f).apply {
            setMargins(dp(16), dp(6), dp(16), 0)
        })
        status = TextView(this).apply {
            gravity = Gravity.CENTER
            setPadding(dp(20), dp(12), dp(20), dp(10))
            setTextColor(0xFF6B5751.toInt())
            textSize = 14f
            accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            text = when {
                !cameraAvailable -> getString(R.string.select_a_qr_image_from_photos)
                cameraRequested -> getString(R.string.place_the_qr_code_in_the)
                else -> getString(R.string.scan_with_the_camera_or_select)
            }
        }
        root.addView(status, LinearLayout.LayoutParams(-1, -2))
        root.addView(actions(), LinearLayout.LayoutParams(-1, -2))
        updateActions()
        setContentView(root)
        ViewCompat.requestApplyInsets(root)
    }

    private fun header() = FrameLayout(this).apply {
        addView(TextView(context).apply {
            text = getString(R.string.scan_qr_code)
            textSize = 18f
            typeface = Typeface.create("sans-serif-medium", Typeface.NORMAL)
            gravity = Gravity.CENTER
            setTextColor(ink)
        }, FrameLayout.LayoutParams(-1, -1))
        addView(ImageButton(context).apply {
            contentDescription = getString(R.string.back)
            setImageResource(R.drawable.player_back)
            imageTintList = ColorStateList.valueOf(ink)
            background = actionBackground(0xFFFFE6E7.toInt())
            setOnClickListener { finish() }
        }, FrameLayout.LayoutParams(dp(48), dp(48), Gravity.START or Gravity.CENTER_VERTICAL).apply {
            marginStart = dp(12)
        })
    }

    private fun actions() = LinearLayout(this).apply {
        setPadding(dp(16), 0, dp(16), dp(16))
        camera = actionButton(getString(R.string.open_camera), R.drawable.qr_camera, primary = true) {
            photoReadFailed = false
            cameraRequested = true
            startPreview()
        }
        album = actionButton(getString(R.string.photos), R.drawable.qr_album, primary = false, onClick = ::choosePhoto)
        addView(camera, LinearLayout.LayoutParams(0, -2, 1f).apply { marginEnd = dp(10) })
        addView(album, LinearLayout.LayoutParams(0, -2, 1f))
    }

    private fun actionButton(label: String, icon: Int, primary: Boolean, onClick: () -> Unit) = Button(this).apply {
        text = label
        textSize = 15f
        isAllCaps = false
        gravity = Gravity.START or Gravity.CENTER_VERTICAL
        minWidth = 0
        minimumHeight = dp(52)
        stateListAnimator = null
        val textColor = if (primary) Color.WHITE else ink
        setTextColor(textColor)
        compoundDrawableTintList = ColorStateList.valueOf(textColor)
        setCompoundDrawablesRelativeWithIntrinsicBounds(icon, 0, 0, 0)
        compoundDrawablePadding = dp(8)
        setPadding(dp(16), dp(10), dp(16), dp(10))
        background = actionBackground(if (primary) accent else Color.WHITE, bordered = !primary)
        setOnClickListener { onClick() }
    }

    private fun actionBackground(color: Int, bordered: Boolean = false) = RippleDrawable(
        ColorStateList.valueOf(ColorUtils.setAlphaComponent(accent, 0x24)),
        GradientDrawable().apply {
            setColor(color)
            cornerRadius = dp(16).toFloat()
            if (bordered) setStroke(dp(1), outline)
        },
        null,
    )

    private fun updateActions() {
        camera.visibility = if (cameraAvailable && !guide.scanning) View.VISIBLE else View.GONE
        val ready = !decodingPhoto && !permissionPending && !previewing
        camera.isEnabled = ready
        camera.alpha = if (ready) 1f else .6f
        album.isEnabled = !decodingPhoto
    }

    private fun cameraUnavailable(message: String) {
        cameraRequested = false
        previewing = false
        guide.scanning = false
        scanner.visibility = View.INVISIBLE
        status.text = message
        updateActions()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        startPreview()
    }

    override fun onPause() {
        resumed = false
        if (previewing) {
            previewing = false
            scanner.pause()
            guide.scanning = false
            scanner.visibility = View.INVISIBLE
            updateActions()
        }
        super.onPause()
    }

    private fun startPreview() {
        if (!cameraAvailable || !cameraRequested || !resumed || previewing || decodingPhoto || delivered) return
        if (checkSelfPermission(Manifest.permission.CAMERA) != PackageManager.PERMISSION_GRANTED) {
            if (!permissionPending) {
                permissionPending = true
                updateActions()
                requestPermissions(arrayOf(Manifest.permission.CAMERA), CAMERA_PERMISSION)
            }
            return
        }
        previewing = true
        if (!photoReadFailed) status.text = getString(R.string.opening_camera)
        scanner.visibility = View.VISIBLE
        updateActions()
        scanner.decodeContinuous { result -> finishWith(result.text) }
        scanner.resume()
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean("cameraRequested", cameraRequested)
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code != CAMERA_PERMISSION) return
        permissionPending = false
        if (results.firstOrNull() == PackageManager.PERMISSION_GRANTED) startPreview()
        else cameraUnavailable(getString(R.string.camera_permission_is_unavailable_select_a))
        updateActions()
    }

    private fun choosePhoto() {
        if (decodingPhoto) return
        try {
            startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = "image/*"
            }, PICK_PHOTO)
        } catch (_: ActivityNotFoundException) {
            status.text = getString(R.string.could_not_open_photos)
        }
    }

    @Deprecated("Uses the Activity result callback")
    override fun onActivityResult(code: Int, result: Int, data: Intent?) {
        super.onActivityResult(code, result, data)
        val uri = data?.data ?: return
        if (code != PICK_PHOTO || result != RESULT_OK) return
        decodingPhoto = true
        photoReadFailed = false
        status.text = getString(R.string.reading_image)
        updateActions()
        Thread {
            val value = runCatching {
                val bitmap = decodeLocalImage(contentResolver, uri, 1600)
                try {
                    val pixels = IntArray(bitmap.width * bitmap.height)
                    bitmap.getPixels(pixels, 0, bitmap.width, 0, 0, bitmap.width, bitmap.height)
                    val source = RGBLuminanceSource(bitmap.width, bitmap.height, pixels)
                    val reader = QRCodeReader()
                    val hints = mapOf(DecodeHintType.TRY_HARDER to true)
                    try {
                        reader.decode(BinaryBitmap(HybridBinarizer(source)), hints).text
                    } catch (_: ReaderException) {
                        reader.decode(BinaryBitmap(HybridBinarizer(source.invert())), hints).text
                    }
                } finally {
                    bitmap.recycle()
                }
            }.getOrNull()
            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                decodingPhoto = false
                updateActions()
                if (!value.isNullOrBlank()) finishWith(value)
                else {
                    photoReadFailed = true
                    startPreview()
                    status.text = getString(R.string.no_qr_code_found_try_a)
                }
            }
        }.start()
    }

    private fun finishWith(text: String?) {
        if (delivered || text.isNullOrBlank() || isFinishing) return
        delivered = true
        setResult(RESULT_OK, Intent().putExtra(RESULT_TEXT, text))
        finish()
    }

    private fun dp(value: Int) = (resources.displayMetrics.density * value + .5f).toInt()
}
