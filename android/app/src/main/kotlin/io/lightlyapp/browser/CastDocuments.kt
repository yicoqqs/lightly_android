package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.util.concurrent.Executors

internal class CastDocuments(
    private val context: Context,
    private val verify: (Uri) -> Uri,
) {
    companion object {
        val methods = setOf("openCastDocument", "readCastDocument", "closeCastDocument")
    }

    private data class Document(val stream: FileInputStream, val offset: Long, val length: Long)

    private val resolver = context.contentResolver
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val documents = mutableMapOf<Int, Document>()
    private var nextId = 0

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        worker.execute {
            try {
                val value: Any? = when (call.method) {
                    "openCastDocument" -> open(requireNotNull(call.argument<String>("uri")))
                    "readCastDocument" -> read(
                        requireNotNull(call.argument<Int>("id")),
                        requireNotNull(call.argument<Number>("offset")).toLong(),
                        requireNotNull(call.argument<Int>("length")),
                    )
                    else -> {
                        documents.remove(call.argument<Int>("id"))?.stream?.close()
                        null
                    }
                }
                main.post { result.success(value) }
            } catch (_: Exception) {
                main.post { result.error("cast_document_unreadable", context.getString(R.string.could_not_read_the_video_for), null) }
            }
        }
    }

    private fun open(source: String): Map<String, Number> {
        val descriptor = requireNotNull(resolver.openAssetFileDescriptor(verify(Uri.parse(source)), "r"))
        try {
            val length = descriptor.length
            require(length > 0)
            val stream = descriptor.createInputStream()
            try {
                check(stream.channel.read(ByteBuffer.allocate(1), descriptor.startOffset) == 1)
                val id = nextId++
                documents[id] = Document(stream, descriptor.startOffset, length)
                return mapOf("id" to id, "length" to length)
            } catch (error: Exception) {
                stream.close()
                throw error
            }
        } catch (error: Exception) {
            descriptor.close()
            throw error
        }
    }

    private fun read(id: Int, offset: Long, length: Int): ByteArray {
        val document = requireNotNull(documents[id])
        require(length in 1..512 * 1024 && offset in 0 until document.length)
        val count = minOf(length.toLong(), document.length - offset).toInt()
        val buffer = ByteBuffer.allocate(count)
        val read = document.stream.channel.read(buffer, document.offset + offset)
        check(read > 0)
        return if (read == count) buffer.array() else buffer.array().copyOf(read)
    }

    fun close() {
        worker.execute {
            documents.values.forEach { runCatching { it.stream.close() } }
            documents.clear()
        }
        worker.shutdown()
    }
}
