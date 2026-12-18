package io.lightlyapp.browser

import android.content.Context
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.MediaExtractor
import android.media.MediaFormat
import android.net.Uri
import android.os.Build
import android.view.Gravity
import android.view.View
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import java.text.NumberFormat
import kotlin.math.roundToInt

internal data class PlaybackVideoFormat(
    val size: Pair<Int, Int>? = null,
    val fps: Double? = null,
    val bitrate: Long? = null,
    val estimatedFps: Boolean = false,
    val estimatedBitrate: Boolean = false,
    val fieldsPerSecond: Double? = null,
    val samplesPerSecond: Double? = null,
    val declaredFps: Boolean = false,
    val color: PlaybackColor? = null,
)

internal fun videoDimensions(width: Int, height: Int) =
    (width to height).takeIf { width > 0 && height > 0 }

internal fun MediaFormat.playbackVideoFormat() = PlaybackVideoFormat(
    size = videoDimensions(number(MediaFormat.KEY_WIDTH)?.toInt() ?: 0, number(MediaFormat.KEY_HEIGHT)?.toInt() ?: 0),
    fps = number(MediaFormat.KEY_FRAME_RATE)?.takeIf { it > 0 && it.isFinite() },
    bitrate = number(MediaFormat.KEY_BIT_RATE)?.toLong()?.takeIf { it > 0 },
    color = runCatching { playbackColor() }.getOrNull(),
)

private fun MediaFormat.number(key: String): Double? =
    runCatching { getInteger(key).toDouble() }.getOrNull()
        ?: runCatching { getFloat(key).toDouble() }.getOrNull()
        ?: runCatching { getLong(key).toDouble() }.getOrNull()

internal fun readLocalPlaybackFormat(
    context: Context,
    uri: Uri,
    playerSize: Pair<Int, Int>?,
): PlaybackVideoFormat? = probePlaybackFormat(playerSize) {
    it.setDataSource(context, uri, null)
}

internal fun probePlaybackFormat(
    playerSize: Pair<Int, Int>?,
    open: (MediaExtractor) -> Unit,
): PlaybackVideoFormat? = runCatching {
    val extractor = MediaExtractor()
    try {
        open(extractor)
        val tracks = (0 until extractor.trackCount).map { it to extractor.getTrackFormat(it) }
            .filter { (_, track) -> track.getString(MediaFormat.KEY_MIME)?.startsWith("video/") == true }
        val (index, metadata) = tracks.firstOrNull { it.second.playbackVideoFormat().size == playerSize }
            ?: tracks.firstOrNull() ?: return@runCatching null
        val format = metadata.playbackVideoFormat()
        if (format.fps != null && format.bitrate != null) return@runCatching format

        extractor.selectTrack(index)
        var earliest = Long.MAX_VALUE
        var latest = 0L
        var frames = 0
        var bytes = 0L
        while (frames < 180 && !Thread.currentThread().isInterrupted) {
            val time = extractor.sampleTime
            if (time < 0) break
            earliest = minOf(earliest, time)
            latest = maxOf(latest, time)
            if (Build.VERSION.SDK_INT >= 28 && format.bitrate == null) {
                bytes += extractor.sampleSize.coerceAtLeast(0)
            }
            frames++
            if (latest - earliest >= 3_000_000 || !extractor.advance()) break
        }
        val span = latest - earliest
        if (frames < 2 || span < 250_000) return@runCatching format
        val sampledFps = (frames - 1) * 1_000_000.0 / span
        val sampledBitrate = if (bytes > 0) (bytes * 8.0 * sampledFps / frames).toLong() else null
        format.copy(
            fps = format.fps ?: sampledFps,
            bitrate = format.bitrate ?: sampledBitrate,
            estimatedFps = format.fps == null,
            estimatedBitrate = format.bitrate == null && sampledBitrate != null,
        )
    } finally {
        extractor.release()
    }
}.getOrNull()

internal class PlaybackVideoInfo(context: Context, accent: Int) : ScrollView(context) {
    private val panel = LinearLayout(context)
    private val sourceSection = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    private val outputSection = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    private val divider = View(context).apply { setBackgroundColor(0x32FFFFFF) }
    private val metricFormat = NumberFormat.getNumberInstance().apply {
        maximumFractionDigits = 2
        isGroupingUsed = false
    }
    private val source: List<TextView>
    private val output: List<TextView>

    init {
        addView(panel, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        visibility = GONE
        isClickable = true
        setPadding(dp(14), dp(10), dp(14), dp(10))
        background = GradientDrawable().apply {
            cornerRadius = dp(14).toFloat()
            setColor(0xEB17191B.toInt())
            setStroke(dp(1), 0x36FFFFFF)
        }
        source = sourceSection.addSection(R.string.playback_video_source, accent, R.string.playback_codec,
            R.string.playback_depth, R.string.playback_color_space, R.string.playback_range)
        output = outputSection.addSection(R.string.playback_video_output, accent, R.string.playback_decoder, R.string.hdr_mode)
        panel.addView(sourceSection)
        panel.addView(divider)
        panel.addView(outputSection)
        setWide(false)
    }

    fun setWide(wide: Boolean) {
        panel.orientation = if (wide) LinearLayout.HORIZONTAL else LinearLayout.VERTICAL
        for (section in listOf(sourceSection, outputSection)) {
            section.layoutParams = if (wide) LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f)
                else LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT)
        }
        divider.layoutParams = if (wide) LinearLayout.LayoutParams(dp(1), LayoutParams.MATCH_PARENT).apply {
            setMargins(dp(12), 0, dp(12), 0)
        } else LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, dp(1)).apply {
            setMargins(0, dp(7), 0, dp(7))
        }
        scrollTo(0, 0)
    }

    fun showValues(format: PlaybackVideoFormat, outputSize: Pair<Int, Int>?, outputFps: Double?,
                   sampling: Boolean, decoder: String? = null, mode: String? = null) {
        val missingSourceMetric = if (sampling) context.getString(R.string.playback_video_metric_sampling) else unknown()
        val bitrate = format.bitrate?.let { bits ->
            val rate = if (bits >= 1_000_000) "${number(bits / 1_000_000.0)} Mbps"
                else "${number(bits / 1000.0)} kbps"
            estimate(rate, format.estimatedBitrate)
        } ?: missingSourceMetric
        val sourceFps = format.fps?.let {
            val fps = "${number(it)} fps"
            if (format.declaredFps) context.getString(R.string.playback_video_declared_fps, fps)
            else estimate(fps, format.estimatedFps)
        } ?: format.samplesPerSecond?.let {
            estimate(context.getString(R.string.playback_video_samples_per_second, number(it)), true)
        } ?: missingSourceMetric
        val fieldRate = format.fieldsPerSecond?.let {
            estimate(context.getString(R.string.playback_video_fields_per_second, number(it)), true)
        }
        val color = format.color
        val depth = color?.info?.lumaBitdepth?.takeIf { it > 0 }?.let { "$it bit" }
        update(source, resolution(format.size), if (fieldRate == null) sourceFps else "$sourceFps\n$fieldRate", bitrate,
            color?.codec, depth, color?.gamut, color?.dynamicRange)
        update(output, resolution(outputSize), outputFps?.let { "${number(it)} fps" } ?: unknown(),
            context.getString(R.string.playback_original_stream_bitrate, bitrate), decoder, mode)
    }

    private fun LinearLayout.addSection(title: Int, accent: Int, vararg extra: Int): List<TextView> {
        addView(TextView(context).apply {
            setText(title)
            setTextColor(accent)
            setTypeface(typeface, Typeface.BOLD)
            textSize = 13f
            setPadding(0, 0, 0, dp(3))
        })
        return intArrayOf(R.string.playback_video_resolution, R.string.playback_video_fps, R.string.playback_video_bitrate, *extra)
            .map { label ->
                val value = TextView(context).apply {
                    textSize = 12f
                    setTextColor(Color.WHITE)
                    fontFeatureSettings = "tnum"
                    gravity = Gravity.END
                }
                addView(LinearLayout(context).apply {
                    gravity = Gravity.CENTER_VERTICAL
                    addView(TextView(context).apply {
                        setText(label)
                        textSize = 12f
                        setTextColor(0xFFC0C5C8.toInt())
                        setPadding(0, 0, dp(14), 0)
                    }, LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
                    addView(value, LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
                }, LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
                value
            }
    }

    private fun update(rows: List<TextView>, vararg values: String?) {
        for ((index, view) in rows.withIndex()) {
            (view.parent as View).visibility =
                if (index >= 3 && values[index] == null) GONE else VISIBLE
            val value = values[index] ?: unknown()
            if (view.text != value) view.text = value
        }
    }

    private fun resolution(size: Pair<Int, Int>?) = size?.let { "${it.first} × ${it.second}" } ?: unknown()
    private fun estimate(value: String, approximate: Boolean) = if (approximate) "≈ $value" else value
    private fun unknown() = context.getString(R.string.playback_video_metric_unknown)
    private fun number(value: Double) = metricFormat.format(value)
    private fun dp(value: Int) = (value * resources.displayMetrics.density).roundToInt()
}
