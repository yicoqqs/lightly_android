package io.lightlyapp.browser

import android.content.ContentValues
import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.database.sqlite.SQLiteOpenHelper
import android.net.Uri

internal class QuickTransferHistory(private val context: Context) {
    data class MediaLocation(val location: String, val tree: Uri?, val media: Uri?)

    private class Database(context: Context) : SQLiteOpenHelper(context, "quick-transfer-history.db", null, 3) {
        override fun onCreate(db: SQLiteDatabase) {
            db.execSQL("""
                CREATE TABLE receipt (
                    id INTEGER PRIMARY KEY, sender TEXT NOT NULL, received_at INTEGER NOT NULL,
                    location TEXT NOT NULL, files INTEGER NOT NULL, folders INTEGER NOT NULL, bytes INTEGER NOT NULL,
                    tree_uri TEXT
                )
            """.trimIndent())
            db.execSQL("""
                CREATE TABLE item (
                    receipt INTEGER NOT NULL REFERENCES receipt(id), parent TEXT NOT NULL, name TEXT NOT NULL,
                    folder INTEGER NOT NULL, bytes INTEGER, media_uri TEXT, mime TEXT, PRIMARY KEY (receipt, parent, name)
                )
            """.trimIndent())
        }

        override fun onUpgrade(db: SQLiteDatabase, oldVersion: Int, newVersion: Int) {
            if (oldVersion < 2) db.execSQL("ALTER TABLE receipt ADD COLUMN tree_uri TEXT")
            if (oldVersion < 3) {
                db.execSQL("ALTER TABLE item ADD COLUMN media_uri TEXT")
                db.execSQL("ALTER TABLE item ADD COLUMN mime TEXT")
            }
        }
    }

    @Synchronized
    fun record(sender: String, location: String, entries: List<QuickTransferProtocol.Entry>, bytes: Long,
        tree: Uri?, mediaUris: Map<List<String>, Uri>): Long =
        Database(context).use { store ->
            val db = store.writableDatabase
            db.beginTransaction()
            try {
                val folders = entries.count { it.directory }
                val id = db.insertOrThrow("receipt", null, ContentValues().apply {
                    put("sender", sender)
                    put("received_at", System.currentTimeMillis())
                    put("location", location)
                    put("files", entries.size - folders)
                    put("folders", folders)
                    put("bytes", bytes)
                    put("tree_uri", tree?.toString())
                })
                insertItems(db, id, entries, mediaUris)
                db.setTransactionSuccessful()
                id
            } finally {
                db.endTransaction()
            }
        }

    @Synchronized
    fun addExtracted(id: Long, entries: List<QuickTransferProtocol.Entry>) {
        Database(context).use { store ->
            val db = store.writableDatabase
            db.beginTransaction()
            try {
                db.rawQuery("SELECT 1 FROM receipt WHERE id = ?", arrayOf(id.toString())).use { cursor ->
                    check(cursor.moveToFirst())
                }
                insertItems(db, id, entries, emptyMap())
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
        }
    }

    private fun insertItems(
        db: SQLiteDatabase, id: Long, entries: List<QuickTransferProtocol.Entry>, mediaUris: Map<List<String>, Uri>,
    ) {
        db.compileStatement("INSERT INTO item (receipt, parent, name, folder, bytes, media_uri, mime) VALUES (?, ?, ?, ?, ?, ?, ?)")
            .use { insert ->
                for (entry in entries) {
                    insert.bindLong(1, id)
                    insert.bindString(2, entry.path.dropLast(1).joinToString("/"))
                    insert.bindString(3, entry.path.last())
                    insert.bindLong(4, if (entry.directory) 1L else 0L)
                    if (entry.directory || entry.size == null) insert.bindNull(5) else insert.bindLong(5, entry.size)
                    val media = mediaUris[entry.path]
                    if (media == null) insert.bindNull(6) else insert.bindString(6, media.toString())
                    if (entry.mime == null) insert.bindNull(7) else insert.bindString(7, entry.mime)
                    insert.executeInsert()
                }
            }
    }

    @Synchronized
    fun mediaLocation(id: Long, path: List<String>): MediaLocation = Database(context).use { store ->
        require(id > 0 && path.size in 1..QuickTransferProtocol.maxDepth)
        val parent = path.dropLast(1).joinToString("/") { QuickTransferProtocol.checkName(it) }
        val name = QuickTransferProtocol.checkName(path.last())
        store.readableDatabase.rawQuery(
            """SELECT receipt.location, receipt.tree_uri, item.media_uri FROM receipt JOIN item ON item.receipt = receipt.id
                WHERE receipt.id = ? AND item.parent = ? AND item.name = ? AND item.folder = 0""",
            arrayOf(id.toString(), parent, name),
        ).use { cursor ->
            check(cursor.moveToFirst())
            MediaLocation(cursor.getString(0), cursor.getString(1)?.let(Uri::parse), cursor.getString(2)?.let(Uri::parse))
        }
    }

    @Synchronized
    fun attachTree(id: Long, tree: Uri) = Database(context).use { store ->
        check(store.writableDatabase.update("receipt", ContentValues().apply {
            put("tree_uri", tree.toString())
        }, "id = ?", arrayOf(id.toString())) == 1)
    }

    @Synchronized
    fun latestFolder(): Uri? = Database(context).use { store ->
        store.readableDatabase.rawQuery(
            "SELECT tree_uri FROM receipt WHERE tree_uri IS NOT NULL ORDER BY id DESC LIMIT 1", null,
        ).use { cursor -> if (cursor.moveToFirst()) Uri.parse(cursor.getString(0)) else null }
    }

    @Synchronized
    fun receipts(): List<Map<String, Any>> = Database(context).use { store ->
        store.readableDatabase.rawQuery(
            "SELECT id, sender, received_at, location, files, folders, bytes FROM receipt ORDER BY id DESC", null,
        ).use { cursor ->
            buildList {
                while (cursor.moveToNext()) add(mapOf(
                    "id" to cursor.getLong(0), "sender" to cursor.getString(1), "receivedAt" to cursor.getLong(2),
                    "location" to cursor.getString(3), "files" to cursor.getInt(4), "folders" to cursor.getInt(5),
                    "bytes" to cursor.getLong(6),
                ))
            }
        }
    }

    @Synchronized
    fun deleteReceipts(ids: Set<Long>) {
        require(ids.isNotEmpty() && ids.all { it > 0 })
        Database(context).use { store ->
            val db = store.writableDatabase
            db.beginTransaction()
            try {
                db.compileStatement("DELETE FROM item WHERE receipt = ?").use { deleteItems ->
                    db.compileStatement("DELETE FROM receipt WHERE id = ?").use { deleteReceipt ->
                        for (id in ids) {
                            deleteItems.bindLong(1, id)
                            deleteItems.executeUpdateDelete()
                            deleteReceipt.bindLong(1, id)
                            deleteReceipt.executeUpdateDelete()
                        }
                    }
                }
                db.setTransactionSuccessful()
            } finally {
                db.endTransaction()
            }
        }
    }

    @Synchronized
    fun contents(id: Long, path: List<String>): List<Map<String, Any?>> = Database(context).use { store ->
        require(id > 0 && path.size <= QuickTransferProtocol.maxDepth)
        val parent = path.joinToString("/") { QuickTransferProtocol.checkName(it) }
        store.readableDatabase.rawQuery(
            "SELECT name, folder, bytes, mime FROM item WHERE receipt = ? AND parent = ? ORDER BY folder DESC, name COLLATE NOCASE",
            arrayOf(id.toString(), parent),
        ).use { cursor ->
            buildList {
                while (cursor.moveToNext()) add(mapOf(
                    "name" to cursor.getString(0), "folder" to (cursor.getInt(1) == 1),
                    "bytes" to if (cursor.isNull(2)) null else cursor.getLong(2),
                    "mime" to cursor.getString(3),
                ))
            }
        }
    }
}
