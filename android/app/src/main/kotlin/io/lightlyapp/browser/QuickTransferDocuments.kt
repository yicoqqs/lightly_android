package io.lightlyapp.browser

import java.io.IOException
import java.io.InputStream
import java.nio.ByteBuffer
import java.nio.CharBuffer
import java.nio.charset.Charset
import java.util.zip.ZipException
import java.util.zip.ZipInputStream

internal object QuickTransferDocuments {
    private const val maxPreviewBytes = 256 * 1024
    private const val maxExpandedBytes = 2L * 1024 * 1024 * 1024

    fun preview(input: InputStream): Map<String, Any> {
        val bytes = ByteArray(maxPreviewBytes + 1)
        var size = 0
        while (size < bytes.size) {
            val count = input.read(bytes, size, bytes.size - size)
            if (count <= 0) break
            size += count
        }
        val truncated = size > maxPreviewBytes
        val length = minOf(size, maxPreviewBytes)
        fun startsWith(vararg prefix: Int) =
            length >= prefix.size && prefix.indices.all { bytes[it].toInt() and 255 == prefix[it] }

        fun decode(charset: Charset, offset: Int = 0): String? {
            val decoded = CharBuffer.allocate(length - offset)
            val result = charset.newDecoder().decode(ByteBuffer.wrap(bytes, offset, length - offset), decoded, !truncated)
            return if (result.isUnderflow) String(decoded.array(), 0, decoded.position()) else null
        }

        val text = when {
            startsWith(0xef, 0xbb, 0xbf) -> decode(Charsets.UTF_8, 3)
            startsWith(0xff, 0xfe) -> decode(Charsets.UTF_16LE, 2)
            startsWith(0xfe, 0xff) -> decode(Charsets.UTF_16BE, 2)
            else -> decode(Charsets.UTF_8) ?: decode(Charset.forName("GB18030"))
        } ?: throw IOException("file_unavailable")
        return mapOf("text" to text, "truncated" to truncated)
    }

    fun extractZip(
        input: InputStream,
        destination: QuickTransferStorage.Destination,
        directory: String,
        parentDepth: Int,
    ): List<QuickTransferProtocol.Entry> {
        val entries = linkedMapOf<List<String>, QuickTransferProtocol.Entry>()
        val buffer = ByteArray(128 * 1024)
        var expanded = 0L
        var count = 0
        fun remember(entry: QuickTransferProtocol.Entry) {
            if (entries.size >= QuickTransferProtocol.maxEntries) throw IOException("archive_limit")
            entries[entry.path] = entry
        }

        try {
            ZipInputStream(input).use { zip ->
                var member = zip.nextEntry ?: throw IOException("archive_invalid")
                val root = listOf(directory)
                destination.createFolder(root, reuseExisting = false)
                remember(QuickTransferProtocol.Entry(root, directory = true, size = null))
                do {
                    if (++count > QuickTransferProtocol.maxEntries) throw IOException("archive_limit")
                    val parts = member.name.removeSuffix("/").split('/')
                    if (parts.first().matches(Regex("^[A-Za-z]:.*"))) throw IOException("archive_invalid")
                    val path = root + parts.map(QuickTransferProtocol::checkName)
                    if (parentDepth + path.size > QuickTransferProtocol.maxDepth) throw IOException("archive_limit")
                    val folderDepth = if (member.isDirectory) path.size else path.lastIndex
                    for (depth in 2..folderDepth) {
                        val folder = path.take(depth)
                        val existing = entries[folder]
                        if (existing?.directory == false) throw IOException("archive_invalid")
                        if (existing == null) {
                            destination.createFolder(folder, reuseExisting = false)
                            remember(QuickTransferProtocol.Entry(folder, directory = true, size = null))
                        }
                    }
                    if (member.isDirectory) {
                        if (zip.read() != -1) throw IOException("archive_invalid")
                    } else {
                        if (entries.containsKey(path)) throw IOException("archive_invalid")
                        if (member.size > maxExpandedBytes - expanded) throw IOException("archive_limit")
                        var written = 0L
                        val entry = QuickTransferProtocol.Entry(path, directory = false, size = null)
                        destination.createFile(entry).use { output ->
                            while (true) {
                                val read = zip.read(buffer)
                                if (read < 0) break
                                if (read > maxExpandedBytes - expanded) throw IOException("archive_limit")
                                output.write(buffer, 0, read)
                                written += read
                                expanded += read
                            }
                        }
                        remember(entry.copy(size = written))
                    }
                    member = zip.nextEntry ?: break
                } while (true)
            }
        } catch (error: ZipException) {
            throw IOException("archive_invalid", error)
        } catch (error: IllegalArgumentException) {
            throw IOException("archive_invalid", error)
        }
        return entries.values.toList()
    }
}
