package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.util.Base64
import android.util.AtomicFile
import android.util.Log
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.security.MessageDigest

/** A receive batch either publishes every verified replacement or restores its originals. */
internal class QuickTransferOverwrites(context: Context) {
    private val resolver = context.contentResolver
    private val root = File(context.filesDir, "quick-transfer-overwrites")

    class Entry internal constructor(
        internal val file: AtomicFile,
        val parent: Uri,
        val originalName: String,
        val stagedName: String,
        val backupName: String,
        private var encodedDigest: String? = null,
    ) {
        internal fun save() = write(file, JSONObject().apply {
            put("parent", parent.toString())
            put("original", originalName)
            put("staged", stagedName)
            put("backup", backupName)
            put("digest", encodedDigest)
        }.toString())

        fun beforePublish(digest: ByteArray) {
            encodedDigest = Base64.encodeToString(digest, Base64.NO_WRAP)
            save()
        }

        fun digest(): ByteArray? = encodedDigest?.let { Base64.decode(it, Base64.NO_WRAP) }
    }

    inner class Batch internal constructor(private val directory: File) {
        private var entries = 0

        fun stage(parent: Uri, name: String): Entry = Entry(
            AtomicFile(File(directory, "${entries++}.json")),
            parent, name, temporaryName(), temporaryName(),
        ).also(Entry::save)

        fun commit() = write(commitFile(directory), "committed")

        fun finish(): Boolean = synchronized(lock) {
            try {
                recover(directory)
            } finally {
                active.remove(directory)
            }
        }
    }

    fun begin(): Batch = synchronized(lock) {
        if (!root.isDirectory && !root.mkdirs()) throw IOException("overwrite_journal_unavailable")
        val directory = File(root, QuickTransferProtocol.newId())
        if (!directory.mkdir()) throw IOException("overwrite_journal_unavailable")
        active.add(directory)
        Batch(directory)
    }

    fun recoverPending() = synchronized(lock) {
        for (directory in root.listFiles().orEmpty()) {
            if (directory.isDirectory && directory !in active && !recover(directory)) {
                Log.w("LightlyTransfer", "Could not restore an interrupted overwrite")
            }
        }
    }

    private fun recover(directory: File): Boolean = runCatching {
        val committed = File(directory, "committed").isFile
        val files = requireNotNull(directory.listFiles()).mapNotNull { file ->
            val name = file.name.removeSuffix(".bak")
            if (name.endsWith(".json")) File(directory, name) else null
        }.distinct()
        val byParent = files.mapNotNull { path ->
            val file = AtomicFile(path)
            runCatching {
                val record = JSONObject(file.readFully().toString(Charsets.UTF_8))
                Entry(file, Uri.parse(record.getString("parent")), record.getString("original"),
                    record.getString("staged"), record.getString("backup"),
                    record.optString("digest").takeIf(String::isNotEmpty))
            }.onFailure { Log.w("LightlyTransfer", "Could not read overwrite record") }.getOrNull()
        }.groupBy(Entry::parent)
        var clean = byParent.values.sumOf { it.size } == files.size
        for ((parent, entries) in byParent) {
            val children = runCatching {
                DownloadDocuments.entries(resolver, parent).associateBy { it["name"] as String }
            }.getOrNull()
            if (children == null) {
                clean = false
                continue
            }
            for (entry in entries) {
                val restored = runCatching { reconcile(entry, children, committed) }.getOrDefault(false)
                if (restored) entry.file.delete() else clean = false
            }
        }
        clean && directory.deleteRecursively()
    }.getOrDefault(false)

    private fun reconcile(entry: Entry, children: Map<String, Map<String, Any>>, committed: Boolean): Boolean {
        fun file(name: String) = children[name]?.let {
            check(it["folder"] != true)
            Uri.parse(it.getValue("uri") as String)
        }
        val staged = file(entry.stagedName)
        val backup = file(entry.backupName)
        if (backup != null) {
            val current = file(entry.originalName)
            if (committed && current != null) {
                check(DocumentsContract.deleteDocument(resolver, backup))
            } else {
                if (current != null) {
                    // A user or another app may have created this name after the interruption.
                    val expected = requireNotNull(entry.digest())
                    check(staged == null && matchesDigest(current, expected))
                    check(DocumentsContract.deleteDocument(resolver, current))
                }
                val restored = requireNotNull(DocumentsContract.renameDocument(resolver, backup, entry.originalName))
                check(resolver.query(restored, arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                    null, null, null)?.use { it.moveToFirst() && it.getString(0) == entry.originalName } == true)
            }
        }
        if (staged != null) check(DocumentsContract.deleteDocument(resolver, staged))
        return true
    }

    private fun matchesDigest(uri: Uri, expected: ByteArray): Boolean {
        val hash = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(QuickTransferProtocol.chunkSize)
        requireNotNull(resolver.openInputStream(uri)).use { input ->
            while (true) {
                val size = input.read(buffer)
                if (size < 0) break
                hash.update(buffer, 0, size)
            }
        }
        return MessageDigest.isEqual(expected, hash.digest())
    }

    companion object {
        private val lock = Any()
        private val active = mutableSetOf<File>()

        private fun temporaryName() = "lightly-${QuickTransferProtocol.newId()}.tmp"
        private fun commitFile(directory: File) = AtomicFile(File(directory, "committed"))

        private fun write(file: AtomicFile, value: String) {
            val output = file.startWrite()
            try {
                output.write(value.toByteArray(Charsets.UTF_8))
                output.fd.sync()
                file.finishWrite(output)
            } catch (error: Exception) {
                file.failWrite(output)
                throw error
            }
            if (file.readFully().toString(Charsets.UTF_8) != value) {
                throw IOException("overwrite_journal_unavailable")
            }
        }
    }
}
