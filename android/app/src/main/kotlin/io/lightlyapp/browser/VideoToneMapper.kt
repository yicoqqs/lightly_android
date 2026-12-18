package io.lightlyapp.browser

import android.content.Context
import android.media.MediaPlayer
import android.util.Log
import android.view.SurfaceHolder
import androidx.annotation.OptIn
import androidx.core.content.ContextCompat
import androidx.media3.common.C
import androidx.media3.common.ColorInfo
import androidx.media3.common.DebugViewProvider
import androidx.media3.common.Effect
import androidx.media3.common.Format
import androidx.media3.common.SurfaceInfo
import androidx.media3.common.VideoFrameProcessingException
import androidx.media3.common.VideoFrameProcessor
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.DefaultVideoFrameProcessor

/** Route decoded frames through Media3's HDR-to-SDR shader, keeping the same player and audio clock. */
@OptIn(UnstableApi::class)
internal class VideoToneMapper(
    private val player: MediaPlayer,
    private val holder: SurfaceHolder,
    private val onReady: () -> Unit,
    private val onFailure: () -> Unit,
) : VideoFrameProcessor.Listener {
    private var processor: VideoFrameProcessor? = null
    var connected = false
        private set

    fun start(context: Context, color: ColorInfo) {
        try {
            val input = color.buildUpon()
                .setColorRange(if (color.colorRange == C.COLOR_RANGE_FULL) C.COLOR_RANGE_FULL else C.COLOR_RANGE_LIMITED)
                .build()
            val format = Format.Builder().setWidth(player.videoWidth).setHeight(player.videoHeight)
                .setColorInfo(input).build()
            val frames = DefaultVideoFrameProcessor.Factory.Builder().build().create(
                context.applicationContext, DebugViewProvider.NONE, ColorInfo.SDR_BT709_LIMITED,
                true, ContextCompat.getMainExecutor(context), this,
            )
            processor = frames
            frames.registerInputStream(
                VideoFrameProcessor.INPUT_TYPE_SURFACE_AUTOMATIC_FRAME_REGISTRATION, format, emptyList(), 0,
            )
        } catch (error: Exception) {
            fail(error)
        }
    }

    override fun onInputStreamRegistered(inputType: Int, format: Format, effects: List<Effect>) {
        val frames = processor ?: return
        try {
            check(holder.surface.isValid)
            // Detach the decoder before the GL producer connects to the same SurfaceView.
            player.setSurface(frames.inputSurface)
            connected = true
            val size = holder.surfaceFrame
            frames.setOutputSurfaceInfo(SurfaceInfo(holder.surface, size.width(), size.height()))
        } catch (error: Exception) {
            fail(error)
            return
        }
        onReady()
    }

    override fun onError(exception: VideoFrameProcessingException) {
        if (processor != null) fail(exception)
    }

    private fun fail(error: Exception) {
        Log.w("VideoToneMapper", "HDR to SDR conversion failed", error)
        onFailure()
    }

    fun release(restoreDisplay: Boolean): Boolean {
        val frames = processor ?: return true
        processor = null
        // Release EGL before reconnecting the original producer. Ignore queued callbacks after release.
        return try {
            frames.release()
            if (restoreDisplay && connected && holder.surface.isValid) player.setDisplay(holder)
            true
        } catch (error: RuntimeException) {
            Log.w("VideoToneMapper", "Could not release the SDR surface cleanly", error)
            false
        }
    }
}
