package io.lightlyapp.browser

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.util.Locale

internal class QuickTransferStorage(context: Context) {
    private val resolver = context.contentResolver
    val downloads = TransferDownloads(context)
    private val overwriteJournal = QuickTransferOverwrites(context)

    fun recoverOverwrites() = overwriteJournal.recoverPending()

    data class Source(val entry: QuickTransferProtocol.Entry, val uri: Uri)
    data class Selection(
        val uri: Uri, val folder: Boolean = false, val children: List<Selection>? = null,
    )
    data class ReceiveConflict(val index: Int, val path: List<String>, val canOverwrite: Boolean)

    private data class Replacement(
        val record: QuickTransferOverwrites.Entry, val original: Map<String, Any>, val incoming: Uri,
        var digest: ByteArray? = null,
    )

    fun listSources(selections: List<Selection>, previous: List<Source>, checkActive: () -> Unit): List<Source> {
        val sources = previous.toMutableList()
        val paths = previous.mapTo(mutableSetOf()) { it.entry.path }
        fun sourceId(uri: Uri) = if (uri.pathSegments.firstOrNull() == "document" || DocumentsContract.isTreeUri(uri))
            Pair(uri.authority, DocumentsContract.getDocumentId(uri))
            else Pair(uri.authority, uri.toString())
        val roots = previous.filter { it.entry.path.size == 1 }
            .mapTo(mutableSetOf()) { sourceId(it.uri) }
        fun add(
            uri: Uri, parent: List<String>, directory: Boolean, displayName: String?, size: Long?, mime: String?,
            children: List<Selection>? = null,
        ) {
            checkActive()
            require(sources.size < QuickTransferProtocol.maxEntries && parent.size < QuickTransferProtocol.maxDepth)
            val name = QuickTransferProtocol.checkName(requireNotNull(displayName))
            val path = parent + name
            require(paths.add(path))
            sources.add(Source(QuickTransferProtocol.Entry(path, directory, size, mime), uri))
            if (children != null) {
                for (child in children) {
                    val (name, length) = metadata(child.uri)
                    val mimeType = if (child.folder) null else resolver.getType(child.uri)
                    add(child.uri, path, child.folder, name, length.takeUnless { child.folder }, mimeType, child.children)
                }
            } else if (directory) {
                val entries = if (TransferDownloads.contains(uri)) downloads.entries(uri)
                    else DownloadDocuments.entries(resolver, uri)
                for (child in entries) {
                    val childUri = Uri.parse(child["uri"] as String)
                    val length = (child["size"] as Number).toLong().takeIf { it > 0 }
                    add(childUri, path, child["folder"] == true, child["name"] as? String, length, child["mime"] as? String)
                }
            }
        }
        for ((selection, folder, children) in selections) {
            checkActive()
            val download = folder && TransferDownloads.contains(selection)
            require(selection.scheme == "content" || download)
            val uri = if (folder && children == null && !download) DownloadDocuments.document(selection) else selection
            if (!roots.add(sourceId(uri))) continue
            val (displayName, size) = if (download) uri.lastPathSegment to null else metadata(uri)
            val original = QuickTransferProtocol.checkName(requireNotNull(displayName))
            var name = original
            var number = 2
            while (listOf(name) in paths) {
                val suffix = " (${number++})"
                val dot = if (folder) -1 else original.lastIndexOf('.').takeIf { it > 0 } ?: -1
                val extension = if (dot < 0) "" else original.substring(dot).takeLast(40)
                val stem = if (dot < 0) original else original.substring(0, dot)
                name = stem.take(255 - suffix.length - extension.length) + suffix + extension
            }
            val mime = if (folder) null else runCatching { resolver.getType(uri) }.getOrNull()
            add(uri, emptyList(), folder, name, if (folder) null else size, mime, children)
        }
        return sources.also { require(it.isNotEmpty()) }
    }

    fun findTreeFile(tree: Uri, path: List<String>): Uri = findTreeEntry(tree, path, folder = false)

    fun findTreeEntry(tree: Uri, path: List<String>, folder: Boolean): Uri {
        var current = DownloadDocuments.document(tree)
        for ((index, part) in path.withIndex()) {
            val last = index == path.lastIndex
            val entry = DownloadDocuments.entries(resolver, current).firstOrNull {
                it["name"] == part && (it["folder"] == true) == (!last || folder)
            } ?: throw IOException("Missing received file")
            current = Uri.parse(entry.getValue("uri") as String)
        }
        return current
    }

    private fun metadata(uri: Uri): Pair<String?, Long?> {
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE)
        return requireNotNull(resolver.query(uri, columns, null, null, null)).use { cursor ->
            check(cursor.moveToFirst())
            val name = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
            val size = cursor.getColumnIndex(OpenableColumns.SIZE)
            (if (name < 0) null else cursor.getString(name)) to
                (if (size < 0 || cursor.isNull(size)) null else cursor.getLong(size).takeIf { it >= 0 })
        }
    }

    fun open(source: Source) = requireNotNull(resolver.openInputStream(source.uri))

    fun folderDestination(tree: Uri, location: String): Destination =
        TreeDestination(DownloadDocuments.document(tree), location)

    fun canSaveToAlbum(entries: List<QuickTransferProtocol.Entry>): Boolean =
        entries.any { !it.directory } && entries.all { it.directory || visualMime(it) != null }

    fun albumDestination(entries: List<QuickTransferProtocol.Entry>): Destination =
        AlbumDestination(if (entries.any { !it.directory && visualMime(it)?.startsWith("image/") == true }) {
            Environment.DIRECTORY_PICTURES
        } else {
            Environment.DIRECTORY_MOVIES
        })

    fun visualMime(entry: QuickTransferProtocol.Entry): String? {
        val extension = entry.path.last().substringAfterLast('.', "").lowercase(Locale.ROOT)
        return sequenceOf(entry.mime, MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension))
            .filterNotNull().firstOrNull { mediaMime.matches(it) }
    }

    private fun createDocument(parent: Uri, type: String, name: String): Uri =
        requireNotNull(DocumentsContract.createDocument(resolver, parent, type, name))

    internal interface Destination {
        val location: String
        val tree: Uri? get() = null
        val mediaUris: Map<List<String>, Uri> get() = emptyMap()
        fun receiveConflicts(
            entries: List<IndexedValue<QuickTransferProtocol.Entry>>, checkActive: () -> Unit,
        ): List<ReceiveConflict> = emptyList()
        fun allowOverwrites(paths: Set<List<String>>) = Unit
        fun createFolder(path: List<String>, reuseExisting: Boolean = true)
        fun createFile(entry: QuickTransferProtocol.Entry): OutputStream
        fun verified(entry: QuickTransferProtocol.Entry, digest: ByteArray) = Unit
        fun publish(checkActive: () -> Unit) = Unit
        fun commitOverwrites() = Unit
        fun finishOverwrites(): Boolean = true
        fun discard(): Boolean
    }

    private inner class TreeDestination(private val root: Uri, override val location: String) : Destination {
        override val tree: Uri get() = root
        private val directories = mutableMapOf(emptyList<String>() to root)
        private val children = mutableMapOf<Uri, Map<String, Map<String, Any>>>()
        private val created = mutableListOf<Pair<Uri, Boolean>>()
        private val originals = mutableMapOf<List<String>, Map<String, Any>>()
        private var overwrites = emptySet<List<String>>()
        private val replacements = mutableMapOf<List<String>, Replacement>()
        private var overwriteBatch: QuickTransferOverwrites.Batch? = null

        override fun receiveConflicts(
            entries: List<IndexedValue<QuickTransferProtocol.Entry>>, checkActive: () -> Unit,
        ): List<ReceiveConflict> {
            recoverOverwrites()
            val existingParents = mutableMapOf(emptyList<String>() to root)
            return buildList {
                for ((index, entry) in entries) {
                    checkActive()
                    val parent = existingParents[entry.path.dropLast(1)] ?: continue
                    val existing = childrenOf(parent)[entry.path.last()] ?: continue
                    val existingIsFolder = existing["folder"] == true
                    if (entry.directory && existingIsFolder) {
                        existingParents[entry.path] = Uri.parse(existing.getValue("uri") as String)
                        continue
                    }
                    val flags = existing["flags"] as Int
                    val needed = Document.FLAG_SUPPORTS_RENAME or Document.FLAG_SUPPORTS_DELETE
                    val canOverwrite = !entry.directory && !existingIsFolder && (flags and needed) == needed
                    if (canOverwrite) originals[entry.path] = existing
                    add(ReceiveConflict(index, entry.path, canOverwrite))
                }
            }
        }

        override fun allowOverwrites(paths: Set<List<String>>) {
            check(paths.all(originals::containsKey))
            overwrites = paths
        }

        override fun createFolder(path: List<String>, reuseExisting: Boolean) {
            val parent = directories.getValue(path.dropLast(1))
            val name = path.last()
            val existing = childrenOf(parent)[name]
            directories[path] = if (existing == null || !reuseExisting) {
                create(parent, name, folder = true)
            } else {
                if (existing["folder"] != true) throw IOException("destination_conflict")
                Uri.parse(existing.getValue("uri") as String)
            }
        }

        override fun createFile(entry: QuickTransferProtocol.Entry): OutputStream {
            val path = entry.path
            val parent = directories.getValue(path.dropLast(1))
            val uri = if (path in overwrites) {
                val batch = overwriteBatch ?: overwriteJournal.begin().also { overwriteBatch = it }
                val record = batch.stage(parent, path.last())
                val staged = create(parent, record.stagedName, folder = false)
                created.removeAt(created.lastIndex)
                replacements[path] = Replacement(record, originals.getValue(path), staged)
                staged
            } else create(parent, path.last(), folder = false)
            return requireNotNull(resolver.openOutputStream(uri, "w")).buffered()
        }

        override fun verified(entry: QuickTransferProtocol.Entry, digest: ByteArray) {
            replacements[entry.path]?.digest = digest
        }

        private fun childrenOf(parent: Uri) = children.getOrPut(parent) {
            DownloadDocuments.entries(resolver, parent, includeFlags = true).associateBy { it.getValue("name") as String }
        }

        private fun create(parent: Uri, name: String, folder: Boolean): Uri {
            val siblings = childrenOf(parent)
            if (name in siblings) throw IOException("destination_conflict")
            val type = if (folder) Document.MIME_TYPE_DIR else "application/octet-stream"
            val uri = createDocument(parent, type, name)
            if (siblings.values.any { it["uri"] == uri.toString() }) throw IOException("destination_conflict")
            created.add(uri to folder)
            if (metadata(uri).first != name) throw IOException("destination_conflict")
            return uri
        }

        override fun publish(checkActive: () -> Unit) {
            // Keep every original available for rollback until the whole batch has been verified.
            val byParent = replacements.values.groupBy { it.record.parent }
            for ((parent, group) in byParent) {
                val siblings = DownloadDocuments.entries(resolver, parent, includeFlags = true)
                    .associateBy { it.getValue("name") }
                for (replacement in group) {
                    checkActive()
                    val original = replacement.original
                    val name = original.getValue("name") as String
                    if (siblings[name] != original) throw IOException("destination_conflict")
                    val backup = requireNotNull(DocumentsContract.renameDocument(
                        resolver, Uri.parse(original.getValue("uri") as String), replacement.record.backupName,
                    ))
                    if (metadata(backup).first != replacement.record.backupName) {
                        throw IOException("destination_conflict")
                    }
                    replacement.record.beforePublish(requireNotNull(replacement.digest))
                    val incoming = requireNotNull(DocumentsContract.renameDocument(
                        resolver, replacement.incoming, name,
                    ))
                    if (metadata(incoming).first != name) throw IOException("destination_conflict")
                }
            }
        }

        override fun commitOverwrites() {
            overwriteBatch?.commit()
        }

        override fun finishOverwrites(): Boolean = overwriteBatch?.finish() ?: true

        override fun discard(): Boolean {
            var removed = finishOverwrites()
            for ((uri, folder) in created.asReversed()) {
                val clean = runCatching {
                    // Leave any items another app has added to a newly created folder.
                    (folder && DownloadDocuments.entries(resolver, uri).isNotEmpty()) ||
                        DocumentsContract.deleteDocument(resolver, uri)
                }.getOrDefault(false)
                removed = clean && removed
            }
            return removed
        }
    }

    private inner class AlbumDestination(override val location: String) : Destination {
        override val mediaUris = mutableMapOf<List<String>, Uri>()
        private val legacyFiles = mutableMapOf<List<String>, Pair<File, String>>()

        override fun createFolder(path: List<String>, reuseExisting: Boolean) = Unit

        override fun createFile(entry: QuickTransferProtocol.Entry): OutputStream {
            val mime = requireNotNull(visualMime(entry))
            val path = entry.path.map(::albumName)
            val displayName = path.last()
            val directory = (listOf(location) + path.dropLast(1)).joinToString("/")
            if (Build.VERSION.SDK_INT < 29) {
                return createLegacyFile(entry.path, displayName, mime, directory)
            }
            val values = mediaValues(displayName, mime).apply {
                put(MediaStore.MediaColumns.RELATIVE_PATH, directory)
                put(MediaStore.MediaColumns.IS_PENDING, 1)
            }
            val uri = requireNotNull(resolver.insert(collection(mime), values))
            mediaUris[entry.path] = uri
            return requireNotNull(resolver.openOutputStream(uri, "w")).buffered()
        }

        @Suppress("DEPRECATION")
        private fun createLegacyFile(path: List<String>, displayName: String, mime: String, directory: String): OutputStream {
            val storage = Environment.getExternalStorageDirectory().canonicalFile
            val album = File(storage, location).canonicalFile
            val root = File(storage, directory).canonicalFile
            require(album.path.startsWith(storage.path + File.separator) &&
                (root == album || root.path.startsWith(album.path + File.separator)))
            if (!root.isDirectory && !root.mkdirs()) throw IOException("Cannot create album directory")
            var file = File(root, displayName)
            if (!file.createNewFile()) {
                val extension = displayName.substringAfterLast('.', "")
                file = File.createTempFile(displayName.substringBeforeLast('.').take(100).padEnd(3, '_'),
                    if (extension.isEmpty()) null else ".$extension", root)
            }
            legacyFiles[path] = file to mime
            return file.outputStream().buffered()
        }

        private fun albumName(name: String) =
            name.replace(unsafeMediaName, "_").trim(' ', '.').ifEmpty { "_" }

        @Suppress("DEPRECATION")
        override fun publish(checkActive: () -> Unit) {
            if (Build.VERSION.SDK_INT >= 29) {
                val ready = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
                for (uri in mediaUris.values) {
                    checkActive()
                    check(resolver.update(uri, ready, null, null) == 1)
                }
            } else {
                for ((path, saved) in legacyFiles) {
                    checkActive()
                    val (file, mime) = saved
                    val values = mediaValues(file.name, mime).apply { put(MediaStore.MediaColumns.DATA, file.path) }
                    mediaUris[path] = requireNotNull(resolver.insert(collection(mime), values))
                }
            }
        }

        override fun discard(): Boolean {
            var removed = true
            for (uri in mediaUris.values) {
                removed = runCatching { resolver.delete(uri, null, null) > 0 }.getOrDefault(false) && removed
            }
            for ((file, _) in legacyFiles.values) {
                removed = runCatching { !file.exists() || file.delete() }.getOrDefault(false) && removed
            }
            return removed
        }

        private fun mediaValues(displayName: String, mime: String) = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, displayName)
            put(MediaStore.MediaColumns.MIME_TYPE, mime)
        }

        private fun collection(mime: String): Uri = if (mime.startsWith("video/")) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
    }

    private companion object {
        val mediaMime = Regex("(?:image|video)/[A-Za-z0-9][A-Za-z0-9.+_-]{0,100}")
        val unsafeMediaName = Regex("""[\\/:*?"<>|\p{Cntrl}]""")
    }
}
