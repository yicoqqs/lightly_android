package io.lightlyapp.browser

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document

internal object DownloadDocuments {
    fun document(uri: Uri): Uri {
        require(uri.scheme == "content" && DocumentsContract.isTreeUri(uri))
        return if (uri.pathSegments.getOrNull(2) == "document") uri else
            DocumentsContract.buildDocumentUriUsingTree(uri, DocumentsContract.getTreeDocumentId(uri))
    }

    fun entries(resolver: ContentResolver, folder: Uri, foldersOnly: Boolean = false): List<Map<String, Any>> {
        val parent = document(folder)
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(parent, DocumentsContract.getDocumentId(parent))
        val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME,
            Document.COLUMN_MIME_TYPE, Document.COLUMN_LAST_MODIFIED, Document.COLUMN_SIZE)
        return requireNotNull(resolver.query(children, columns, null, null, null)).use { cursor ->
            buildList {
                while (cursor.moveToNext()) {
                    val isFolder = cursor.getString(2) == Document.MIME_TYPE_DIR
                    if (foldersOnly && !isFolder) continue
                    add(mapOf(
                        "name" to cursor.getString(1),
                        "uri" to DocumentsContract.buildDocumentUriUsingTree(parent, cursor.getString(0)).toString(),
                        "modified" to cursor.getLong(3),
                        "folder" to isFolder,
                        "mime" to (cursor.getString(2) ?: ""),
                        "size" to cursor.getLong(4),
                    ))
                }
            }
        }
    }

    fun label(context: Context, tree: Uri): String {
        val uri = document(tree)
        val id = DocumentsContract.getDocumentId(uri)
        if (tree.authority == "com.android.externalstorage.documents" && id.startsWith("primary:")) {
            return context.getString(R.string.phone_storage_path, id.substringAfter(':'))
        }
        return context.contentResolver.query(uri, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        } ?: context.getString(R.string.authorized_folder)
    }

    fun createFolder(resolver: ContentResolver, parent: Uri, name: String): Uri =
        requireNotNull(DocumentsContract.createDocument(resolver, document(parent), Document.MIME_TYPE_DIR, name))

    fun canCreateChildren(resolver: ContentResolver, uri: Uri): Boolean =
        resolver.query(document(uri), arrayOf(Document.COLUMN_MIME_TYPE, Document.COLUMN_FLAGS), null, null, null)
            ?.use { cursor ->
                cursor.moveToFirst() && cursor.getString(0) == Document.MIME_TYPE_DIR &&
                    cursor.getInt(1) and Document.FLAG_DIR_SUPPORTS_CREATE != 0
            } == true

    fun isGranted(resolver: ContentResolver, uri: Uri, write: Boolean): Boolean =
        uri.scheme == "content" && DocumentsContract.isTreeUri(uri) &&
            resolver.persistedUriPermissions.any { grant ->
                grant.isReadPermission && (!write || grant.isWritePermission) &&
                    grant.uri.authority == uri.authority &&
                    DocumentsContract.isTreeUri(grant.uri) &&
                    DocumentsContract.getTreeDocumentId(grant.uri) == DocumentsContract.getTreeDocumentId(uri)
            }

    fun manage(
        resolver: ContentResolver,
        operation: String,
        entry: Uri,
        name: String?,
        sourceParent: Uri?,
        destination: Uri?,
    ) {
        require(isGranted(resolver, entry, write = true))
        val source = document(entry)
        when (operation) {
            "delete" -> check(DocumentsContract.deleteDocument(resolver, source))
            "rename" -> {
                val newName = requireNotNull(name)
                val parent = document(requireNotNull(sourceParent))
                require(isGranted(resolver, parent, write = true))
                check(entries(resolver, parent).none { it["name"] == newName })
                checkNotNull(DocumentsContract.renameDocument(resolver, source, newName))
            }
            "copy", "move" -> {
                val parent = document(requireNotNull(sourceParent))
                val target = document(requireNotNull(destination))
                require(isGranted(resolver, parent, write = true) && isGranted(resolver, target, write = true))
                check(target != source && target != parent)
                check(entries(resolver, target).none { it["name"] == requireNotNull(name) })
                checkNotNull(if (operation == "copy") DocumentsContract.copyDocument(resolver, source, target)
                    else DocumentsContract.moveDocument(resolver, source, parent, target))
            }
            else -> error("Unknown document operation")
        }
    }

    fun subfolders(resolver: ContentResolver, root: Uri, parts: List<String>): Uri {
        var parent = document(root)
        for (part in parts) {
            val existing = entries(resolver, parent, foldersOnly = true).firstOrNull { it["name"] == part }?.get("uri") as? String
            parent = if (existing == null) createFolder(resolver, parent, part) else Uri.parse(existing)
        }
        return parent
    }
}
