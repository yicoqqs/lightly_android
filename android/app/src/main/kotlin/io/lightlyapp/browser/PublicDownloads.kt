package io.lightlyapp.browser

import android.content.ContentValues
import android.content.ContentUris
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.provider.DocumentsContract
import android.webkit.MimeTypeMap
import androidx.annotation.RequiresApi
import org.json.JSONObject
import java.io.File
import java.io.RandomAccessFile
import java.util.UUID
import java.util.concurrent.Executors

@RequiresApi(29)
internal object PublicDownloads {
    private val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
    private const val pending = MediaStore.MediaColumns.IS_PENDING
    private val worker = Executors.newSingleThreadExecutor()

    fun enqueue(operation: () -> Unit) = worker.execute(operation)

    fun supportsDirectWrites(directory: File): Boolean {
        val probe = File(directory, "lightly-storage-probe-${UUID.randomUUID()}")
        val partial = File(probe, "http-probe.clear-part")
        val video = File(probe, "probe.mp4")
        val archive = File(probe, "probe.zip")
        val scratch = File(probe, ".lightly-hls-probe")
        val segment = File(scratch, "segment.ts")
        val merged = File(probe, "merged.ts")
        return try {
            if (!probe.mkdir()) return false
            try {
                RandomAccessFile(partial, "rw").use { file ->
                    file.setLength(4)
                    file.seek(3)
                    file.write(42)
                }
                check(partial.renameTo(video))
                check(video.readBytes().contentEquals(byteArrayOf(0, 0, 0, 42)))
                archive.writeBytes(byteArrayOf(1))
                check(scratch.mkdir())
                segment.writeBytes(byteArrayOf(1))
                check(segment.renameTo(merged))
                true
            } finally {
                merged.delete()
                segment.delete()
                scratch.delete()
                archive.delete()
                video.delete()
                partial.delete()
                probe.delete()
            }
        } catch (_: Exception) {
            false
        }
    }

    fun entries(context: Context, relative: String, includeVideos: Boolean = false): List<Map<String, Any>> {
        val parent = publicPath(relative)
        val folders = mutableMapOf<String, Long>()
        val files = mutableListOf<Map<String, Any>>()
        val fileNames = mutableSetOf<String>()
        val columns = arrayOf(MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.DATE_MODIFIED,
            MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.SIZE, MediaStore.MediaColumns._ID)
        val pathColumn = MediaStore.MediaColumns.RELATIVE_PATH
        fun read(source: Uri, readOnly: Boolean) {
            context.contentResolver.query(source, columns,
                "($pathColumn = ? OR $pathColumn LIKE ?) AND $pending = 0", arrayOf(parent, "$parent%"), null)?.use { cursor ->
                while (cursor.moveToNext()) {
                    val path = cursor.getString(0) ?: continue
                    val modified = cursor.getLong(1) * 1000L
                    if (path == parent) {
                        val name = cursor.getString(2) ?: continue
                        if (!fileNames.add(name)) continue
                        files.add(mapOf("name" to name, "modified" to modified, "folder" to false,
                            "readOnly" to readOnly,
                            "size" to cursor.getLong(3),
                            "uri" to ContentUris.withAppendedId(source, cursor.getLong(4)).toString()))
                    } else if (path.startsWith(parent)) {
                        val child = path.removePrefix(parent).substringBefore('/')
                        if (child.isNotEmpty()) folders[child] = maxOf(folders[child] ?: 0L, modified)
                    }
                }
            }
        }
        read(collection, false)
        if (includeVideos) {
            try {
                read(MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY), true)
            } catch (_: SecurityException) {
                // The user may have declined or revoked video access.
            }
        }
        return folders.map { (name, modified) -> mapOf("name" to name, "modified" to modified, "folder" to true) } + files
    }

    private fun publicPath(relative: String): String {
        if (relative.isEmpty()) return "${Environment.DIRECTORY_DOWNLOADS}/"
        require(relative.split('/').all { it.isNotBlank() && it != "." && it != ".." && '\\' !in it })
        return "${Environment.DIRECTORY_DOWNLOADS}/$relative/"
    }

    fun manageFile(context: Context, uri: Uri, operation: String, name: String?, relative: String?): Uri? {
        val resolver = context.contentResolver
        val columns = arrayOf(MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.MediaColumns.RELATIVE_PATH,
            MediaStore.MediaColumns.MIME_TYPE, MediaStore.MediaColumns.OWNER_PACKAGE_NAME)
        requireNotNull(resolver.query(uri, columns, null, null, null)).use { cursor ->
            check(cursor.moveToFirst())
            check(cursor.getString(3) == context.packageName)
            val currentName = cursor.getString(0)
            val currentPath = cursor.getString(1)
            check(currentPath.startsWith(publicPath("")))
            val mime = cursor.getString(2) ?: "application/octet-stream"
            return when (operation) {
                "delete" -> {
                    check(resolver.delete(uri, null, null) == 1)
                    null
                }
                "rename", "move", "copy" -> {
                    val targetName = name ?: currentName
                    val targetPath = if (relative == null) currentPath else publicPath(relative)
                    if (operation != "copy" && targetPath == currentPath && targetName == currentName) return uri
                    val occupied = resolver.query(collection, arrayOf(MediaStore.MediaColumns._ID),
                        "${MediaStore.MediaColumns.RELATIVE_PATH} = ? AND ${MediaStore.MediaColumns.DISPLAY_NAME} = ?",
                        arrayOf(targetPath, targetName), null)
                    check(requireNotNull(occupied).use { !it.moveToFirst() })
                    val values = ContentValues().apply {
                        put(MediaStore.MediaColumns.DISPLAY_NAME, targetName)
                        put(MediaStore.MediaColumns.RELATIVE_PATH, targetPath)
                    }
                    if (operation != "copy") {
                        check(resolver.update(uri, values, null, null) == 1)
                        return uri
                    }
                    values.put(MediaStore.MediaColumns.MIME_TYPE, mime)
                    values.put(pending, 1)
                    val target = requireNotNull(resolver.insert(collection, values))
                    try {
                        requireNotNull(resolver.openOutputStream(target, "w")).use { output ->
                            requireNotNull(resolver.openInputStream(uri)).use { it.copyTo(output) }
                        }
                        check(resolver.update(target, ContentValues().apply { put(pending, 0) }, null, null) == 1)
                    } catch (error: Exception) {
                        runCatching { resolver.delete(target, null, null) }
                        throw error
                    }
                    target
                }
                else -> error("Unknown file operation")
            }
        }
    }

    fun isFileUri(uri: Uri): Boolean =
        uri.scheme == collection.scheme && uri.authority == collection.authority &&
            uri.pathSegments.dropLast(1) == collection.pathSegments &&
            uri.pathSegments.lastOrNull()?.toLongOrNull() != null

    fun isVideoUri(uri: Uri): Boolean {
        val videos = MediaStore.Video.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        return uri.scheme == videos.scheme && uri.authority == videos.authority &&
            uri.pathSegments.dropLast(1) == videos.pathSegments &&
            uri.pathSegments.lastOrNull()?.toLongOrNull() != null
    }

    fun save(context: Context, task: String, files: List<File>, roots: List<File>, relative: String, tree: Uri?) {
        val journal = context.getSharedPreferences("public-downloads", Context.MODE_PRIVATE)
        val entries = JSONObject(journal.getString(task, "{}") ?: "{}")
        val resolver = context.contentResolver
        for (file in files) {
            val entry = entries.opt(file.path)
            val previous = entryUri(entry)
            val previousState = if (previous == null) null else entryState(context, previous, entry)
            if (previousState == 0) continue

            val root = roots.first { file.path.startsWith(it.path + File.separator) }
            val folder = file.parentFile!!.relativeTo(root).invariantSeparatorsPath
            val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
                ?: "application/octet-stream"
            val uri = previous?.takeIf { previousState == 1 } ?: if (tree == null) {
                val directory = listOf(relative, folder).filter(String::isNotEmpty).joinToString("/")
                requireNotNull(resolver.insert(collection, ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
                    put(MediaStore.MediaColumns.MIME_TYPE, mime)
                    put(MediaStore.MediaColumns.RELATIVE_PATH, publicPath(directory))
                    put(pending, 1)
                }))
            } else {
                val parent = DownloadDocuments.subfolders(resolver, tree, folder.split('/').filter(String::isNotEmpty))
                requireNotNull(DocumentsContract.createDocument(resolver, parent, mime, file.name))
            }
            try {
                val documentEntry = if (tree == null) null else JSONObject().put("uri", uri.toString()).put("pending", true)
                entries.put(file.path, documentEntry ?: uri.toString())
                check(journal.edit().putString(task, entries.toString()).commit())
                requireNotNull(resolver.openOutputStream(uri, "rwt")).use { output ->
                    file.inputStream().use { it.copyTo(output) }
                }
                if (documentEntry == null) {
                    check(resolver.update(uri, ContentValues().apply { put(pending, 0) }, null, null) == 1)
                } else {
                    documentEntry.put("pending", false)
                    check(journal.edit().putString(task, entries.toString()).commit())
                }
            } catch (error: Exception) {
                runCatching { delete(context, uri, tree != null) }
                throw error
            }
        }
    }

    fun forget(context: Context, task: String, delete: Boolean) {
        val journal = context.getSharedPreferences("public-downloads", Context.MODE_PRIVATE)
        val stored = journal.getString(task, null) ?: return
        val entries = JSONObject(stored)
        for (key in entries.keys()) {
            val entry = entries.opt(key)
            val uri = entryUri(entry) ?: continue
            val state = if (delete) entryState(context, uri, entry)
                else runCatching { entryState(context, uri, entry) }.getOrNull()
            if (state != null && (delete || state == 1)) {
                delete(context, uri, entry is JSONObject)
            }
        }
        check(journal.edit().remove(task).commit())
    }

    private fun entryUri(entry: Any?): Uri? = when (entry) {
        is String -> Uri.parse(entry)
        is JSONObject -> Uri.parse(entry.getString("uri"))
        else -> null
    }

    private fun entryState(context: Context, uri: Uri, entry: Any?): Int? = if (entry is JSONObject) {
        context.contentResolver.query(uri, arrayOf(DocumentsContract.Document.COLUMN_DOCUMENT_ID), null, null, null)?.use {
            if (it.moveToFirst()) (if (entry.optBoolean("pending")) 1 else 0) else null
        }
    } else pendingState(context, uri)

    private fun delete(context: Context, uri: Uri, document: Boolean) {
        if (document) check(DocumentsContract.deleteDocument(context.contentResolver, uri))
        else context.contentResolver.delete(uri, null, null)
    }

    private fun pendingState(context: Context, uri: Uri): Int? =
        context.contentResolver.query(uri, arrayOf(pending), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getInt(0) else null
        }
}
