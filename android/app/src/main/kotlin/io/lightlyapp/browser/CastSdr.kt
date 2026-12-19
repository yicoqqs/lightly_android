package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.annotation.OptIn
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.Presentation
import androidx.media3.transformer.*
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File

/** Each replacement server owns its export until the renderer accepts the switch. */
@OptIn(UnstableApi::class)
internal class CastSdr(private val context: Context) {
    companion object {
        val methods = setOf("startCastSdr", "pollCastSdr", "stopCastSdr", "castColorPreference")
    }

    private class Export(val file: File, val transformer: Transformer) {
        var state = "running"
    }
    private val jobs = mutableMapOf<String, Export>()
    private val handler = Handler(Looper.getMainLooper())
    private val directory by lazy {
        File(context.cacheDir, "cast-sdr").apply {
            mkdirs()
            listFiles()?.forEach { it.delete() }
        }
    }

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        val id = requireNotNull(call.argument<String>("id"))
        try {
            when (call.method) {
                "castColorPreference" -> {
                    val prefs = context.getSharedPreferences("cast-color", Context.MODE_PRIVATE)
                    call.argument<Boolean>("enabled")?.let { prefs.edit().putBoolean(id, it).apply() }
                    result.success(prefs.getBoolean(id, false))
                }
                "pollCastSdr" -> result.success(jobs[id]?.state ?: "failed")
                "stopCastSdr" -> {
                    stop(id)
                    result.success(null)
                }
                else -> {
                    val uri = Uri.parse(requireNotNull(call.argument<String>("source")))
                    require(uri.scheme == "http" && uri.host == "127.0.0.1")
                    val item = MediaItem.Builder().setUri(uri)
                        .setClippingConfiguration(MediaItem.ClippingConfiguration.Builder()
                            .setStartPositionMs(call.argument<Number>("offset")!!.toLong()).build())
                    if (call.argument<Boolean>("hls") == true) item.setMimeType(MimeTypes.APPLICATION_M3U8)
                    val edited = EditedMediaItem.Builder(item.build())
                        .setEffects(Effects(emptyList(), listOf(Presentation.createForWidthAndHeight(
                            1920, 1080, Presentation.LAYOUT_SCALE_TO_FIT))))
                        .build()
                    val composition = Composition.Builder(EditedMediaItemSequence.Builder(edited).build())
                        .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
                        .build()
                    val transformer = Transformer.Builder(context)
                        .setVideoMimeType(MimeTypes.VIDEO_H264)
                        .setAudioMimeType(MimeTypes.AUDIO_AAC)
                        .setMuxerFactory(InAppFragmentedMp4Muxer.Factory(1000L))
                        .addListener(object : Transformer.Listener {
                            override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                                jobs[id]?.state = "done"
                            }
                            override fun onError(composition: Composition, exportResult: ExportResult, error: ExportException) {
                                Log.w("LightlyCast", "SDR export failed: ${error.errorCodeName}")
                                jobs[id]?.state = "failed"
                            }
                        }).build()
                    check(directory.usableSpace > 256L * 1024 * 1024)
                    val file = File.createTempFile("video-", ".mp4", directory)
                    val job = Export(file, transformer)
                    jobs[id] = job
                    transformer.start(composition, file.absolutePath)
                    monitor(id, job)
                    result.success(file.absolutePath)
                }
            }
        } catch (error: Exception) {
            if (call.method == "startCastSdr") stop(id)
            result.error("cast_sdr", error.javaClass.simpleName, null)
        }
    }

    private fun monitor(id: String, job: Export) {
        handler.postDelayed({
            if (jobs[id] === job && job.state == "running") {
                if (directory.usableSpace < 256L * 1024 * 1024) stop(id)
                else monitor(id, job)
            }
        }, 1500)
    }

    private fun stop(id: String) {
        val job = jobs.remove(id) ?: return
        try {
            if (job.state == "running") job.transformer.cancel()
        } finally {
            job.file.delete()
        }
    }

    fun close() {
        handler.removeCallbacksAndMessages(null)
        jobs.keys.toList().forEach(::stop)
    }
}
