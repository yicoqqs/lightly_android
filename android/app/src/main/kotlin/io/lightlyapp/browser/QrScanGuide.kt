package io.lightlyapp.browser

import android.animation.ValueAnimator
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.os.Build
import android.os.SystemClock
import android.view.View
import androidx.core.graphics.ColorUtils

internal fun qrScanFrame(bounds: Rect, maxSide: Int): Rect {
    val side = (minOf(bounds.width(), bounds.height()) * .72f).toInt().coerceAtMost(maxSide)
    val left = bounds.centerX() - side / 2
    val top = bounds.centerY() - side / 2
    return Rect(left, top, left + side, top + side)
}

internal class QrScanGuide(
    context: Context,
    private val cameraFrame: () -> Rect?,
) : View(context) {
    private val density = resources.displayMetrics.density
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val path = Path()
    private val frame = RectF()
    private val gold = 0xFFFFD36F.toInt()

    var scanning = false
        set(value) {
            field = value
            invalidate()
        }

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val target = (if (scanning) cameraFrame() else null)
            ?: qrScanFrame(Rect(0, 0, width, height), (280 * density).toInt())
        if (target.isEmpty) return
        frame.set(target)
        val radius = minOf(18 * density, frame.width() / 6)
        val arm = minOf(34 * density, frame.width() / 4)

        if (scanning) {
            path.reset()
            path.fillType = Path.FillType.EVEN_ODD
            path.addRect(0f, 0f, width.toFloat(), height.toFloat(), Path.Direction.CW)
            path.addRoundRect(frame, radius, radius, Path.Direction.CW)
            paint.style = Paint.Style.FILL
            paint.color = 0x70170D0D
            canvas.drawPath(path, paint)
        }

        paint.style = Paint.Style.STROKE
        paint.strokeWidth = density
        paint.color = ColorUtils.setAlphaComponent(gold, 0x4C)
        canvas.drawRoundRect(frame, radius, radius, paint)

        path.reset()
        path.moveTo(frame.left, frame.top + arm)
        path.lineTo(frame.left, frame.top + radius)
        path.quadTo(frame.left, frame.top, frame.left + radius, frame.top)
        path.lineTo(frame.left + arm, frame.top)
        paint.strokeWidth = 3 * density
        paint.color = gold
        canvas.save()
        repeat(4) {
            canvas.drawPath(path, paint)
            canvas.rotate(90f, frame.centerX(), frame.centerY())
        }
        canvas.restore()

        if (scanning) {
            if (Build.VERSION.SDK_INT < 26 || ValueAnimator.areAnimatorsEnabled()) {
                val elapsed = (SystemClock.uptimeMillis() % 3_000) / 1_500f
                val progress = 1 - kotlin.math.abs(elapsed - 1)
                val y = frame.top + radius + (frame.height() - radius * 2) * progress
                paint.strokeWidth = 2 * density
                canvas.drawLine(frame.left + radius, y, frame.right - radius, y, paint)
                postInvalidateDelayed(32)
            }
        } else {
            drawQrMark(canvas)
        }
    }

    private fun drawQrMark(canvas: Canvas) {
        val cell = minOf(18 * density, frame.width() / 7)
        val spacing = cell * 1.5f
        val left = frame.centerX() - (spacing + cell) / 2
        val top = frame.centerY() - (spacing + cell) / 2
        paint.color = ColorUtils.setAlphaComponent(gold, 0xAE)
        paint.strokeWidth = 2 * density
        paint.style = Paint.Style.STROKE
        canvas.drawRoundRect(left, top, left + cell, top + cell, 3 * density, 3 * density, paint)
        canvas.drawRoundRect(left + spacing, top, left + spacing + cell, top + cell, 3 * density, 3 * density, paint)
        canvas.drawRoundRect(left, top + spacing, left + cell, top + spacing + cell, 3 * density, 3 * density, paint)
        paint.style = Paint.Style.FILL
        canvas.drawRect(left + spacing, top + spacing, left + spacing + cell / 2, top + spacing + cell / 2, paint)
        canvas.drawRect(left + spacing + cell / 2, top + spacing + cell / 2, left + spacing + cell, top + spacing + cell, paint)
    }
}
