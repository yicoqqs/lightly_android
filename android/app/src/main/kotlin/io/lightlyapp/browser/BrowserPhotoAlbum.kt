package io.lightlyapp.browser

import android.content.ContentValues
import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.annotation.RequiresApi
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors

internal object BrowserPhotoAlbum {
    const val MAX_PAGE_IMAGE_BYTES = 24 * 1024 * 1024

    data class Request(val url: Uri, val filename: String?, val referer: Uri?, val userAgent: String?)

    private val worker = Executors.newSingleThreadExecutor()
    private val unsafeFilename = Regex("""[\\/:*?"<>|\p{Cntrl}]""")

    fun save(context: Context, request: Request, completed: (Boolean) -> Unit) =
        save(context, request.filename ?: request.url.lastPathSegment.orEmpty(), completed) {
            fetch(request, it)
        }

    fun save(context: Context, bytes: ByteArray, completed: (Boolean) -> Unit) =
        save(context, "image-${System.currentTimeMillis()}", completed) { it.writeBytes(bytes) }

    private fun save(context: Context, name: String, completed: (Boolean) -> Unit, write: (File) -> Unit) {
        worker.execute {
            val saved = runCatching { savePhoto(context, name, write) }.isSuccess
            completed(saved)
        }
    }

    private fun savePhoto(context: Context, name: String, write: (File) -> Unit) {
        val temporary = File.createTempFile("browser-photo-", ".tmp", context.cacheDir)
        try {
            write(temporary)
            val image = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            BitmapFactory.decodeFile(temporary.path, image)
            val mime = image.outMimeType?.takeIf { it.startsWith("image/") }
            check(mime != null && image.outWidth > 0 && image.outHeight > 0)
            val extension = if (mime == "image/jpeg") "jpg"
                else MimeTypeMap.getSingleton().getExtensionFromMimeType(mime)
                    ?: throw IOException("Image format cannot be stored in the gallery")
            val stem = name.removeSuffix("@f_auto").substringBeforeLast('.').replace(unsafeFilename, "_")
                .trim(' ', '.').take(100).ifEmpty { "image" }
            val displayName = "$stem.${extension.lowercase(Locale.ROOT)}"
            val values = ContentValues().apply {
                put(MediaStore.Images.Media.DISPLAY_NAME, displayName)
                put(MediaStore.Images.Media.MIME_TYPE, mime)
                put(MediaStore.Images.Media.WIDTH, image.outWidth)
                put(MediaStore.Images.Media.HEIGHT, image.outHeight)
            }
            if (Build.VERSION.SDK_INT >= 29) saveScoped(context, temporary, values)
            else saveLegacy(context, temporary, displayName, values)
        } finally {
            temporary.delete()
        }
    }

    private fun fetch(request: Request, temporary: File) {
        val connection = URL(request.url.toString()).openConnection() as HttpURLConnection
        try {
            connection.connectTimeout = 8_000
            connection.readTimeout = 15_000
            connection.setRequestProperty("Accept", "image/*,*/*;q=0.8")
            request.referer?.let { connection.setRequestProperty("Referer", it.toString()) }
            request.userAgent?.let { connection.setRequestProperty("User-Agent", it) }
            check(connection.responseCode in 200..299)
            val length = connection.contentLengthLong
            val received = connection.inputStream.use { input ->
                temporary.outputStream().use { output -> input.copyTo(output) }
            }
            check(received > 0 && (length < 0 || received == length))
        } finally {
            connection.disconnect()
        }
    }

    @RequiresApi(29)
    private fun saveScoped(context: Context, temporary: File, values: ContentValues) {
        val resolver = context.contentResolver
        val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        values.put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/lightly")
        values.put(MediaStore.Images.Media.IS_PENDING, 1)
        val photo = checkNotNull(resolver.insert(collection, values))
        try {
            checkNotNull(resolver.openOutputStream(photo, "w")).use { destination ->
                temporary.inputStream().use { it.copyTo(destination) }
            }
            val ready = ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) }
            check(resolver.update(photo, ready, null, null) == 1)
        } catch (error: Exception) {
            runCatching { resolver.delete(photo, null, null) }
            throw error
        }
    }

    @Suppress("DEPRECATION")
    private fun saveLegacy(context: Context, temporary: File, displayName: String, values: ContentValues) {
        val pictures = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_PICTURES)
        val directory = File(pictures, "lightly")
        check(directory.isDirectory || directory.mkdirs())
        var photo = File(directory, displayName)
        if (!photo.createNewFile()) {
            val stem = displayName.substringBeforeLast('.')
            val extension = displayName.substringAfterLast('.')
            photo = File(directory, "$stem-${UUID.randomUUID().toString().take(8)}.$extension")
            check(photo.createNewFile())
        }
        try {
            photo.outputStream().use { destination ->
                temporary.inputStream().use { it.copyTo(destination) }
            }
            values.put(MediaStore.Images.Media.DISPLAY_NAME, photo.name)
            values.put(MediaStore.Images.Media.DATA, photo.absolutePath)
            checkNotNull(context.contentResolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values))
        } catch (error: Exception) {
            photo.delete()
            throw error
        }
    }
}
