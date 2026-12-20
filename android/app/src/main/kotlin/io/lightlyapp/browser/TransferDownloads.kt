package io.lightlyapp.browser

import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import androidx.core.content.FileProvider
import java.io.File

/** Read-only picker rooted at Download, which cannot be granted as a SAF tree. */
internal class TransferDownloads(private val context: Context) {
    companion object {
        val root = Uri.parse("lightly-download:/Download")
        fun contains(uri: Uri) = uri.scheme == root.scheme && uri.pathSegments.firstOrNull() == "Download"
    }

    private val resolver = context.contentResolver
    private val directory = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)

    fun entries(uri: Uri): List<Map<String, Any>> {
        require(contains(uri))
        val parts = uri.pathSegments.drop(1)
        parts.forEach { QuickTransferProtocol.checkName(it) }
        val relative = parts.joinToString("/")
        val rows = linkedMapOf<String, Map<String, Any>>()
        fun folder(name: String) {
            rows[name] = mapOf("name" to name, "folder" to true,
                "uri" to Uri.withAppendedPath(uri, Uri.encode(name)).toString())
        }
        // Preserve access to previously authorized subfolders, including unindexed files.
        val prefix = "primary:" + uri.pathSegments.joinToString("/")
        for (grant in resolver.persistedUriPermissions) {
            val tree = grant.uri
            if (!grant.isReadPermission || tree.authority != "com.android.externalstorage.documents" ||
                !DocumentsContract.isTreeUri(tree)) continue
            val id = DocumentsContract.getTreeDocumentId(tree)
            if (prefix == id || prefix.startsWith("$id/")) {
                val doc = DocumentsContract.buildDocumentUriUsingTree(tree, prefix)
                runCatching { DownloadDocuments.entries(resolver, doc) }.getOrNull()?.let { entries ->
                    for (entry in entries) {
                        val name = entry["name"] as String
                        if (entry["folder"] == true) folder(name) else rows[name] = entry
                    }
                    return rows.values.toList()
                }
            }
            if (id.startsWith("$prefix/")) folder(id.removePrefix("$prefix/").substringBefore('/'))
        }
        if (Build.VERSION.SDK_INT >= 29) {
            val indexed = try {
                PublicDownloads.entries(context, relative, includeVideos = true)
            } catch (_: SecurityException) { emptyList() }
            for (entry in indexed) {
                val name = entry["name"] as String
                if (entry["folder"] == true) folder(name) else rows[name] = entry
            }
        }
        val parent = File(directory, relative)
        if (parent.canonicalFile == parent.absoluteFile) {
            for (file in parent.listFiles().orEmpty()) {
                if (file.name in rows || !file.canRead() || file.canonicalFile != file.absoluteFile) continue
                if (file.isDirectory) folder(file.name)
                else if (file.isFile) {
                    val source = FileProvider.getUriForFile(context, "${context.packageName}.download_files", file)
                    rows[file.name] = mapOf("name" to file.name, "folder" to false, "size" to file.length(),
                        "uri" to source.toString())
                }
            }
        }
        return rows.values.toList()
    }
}
