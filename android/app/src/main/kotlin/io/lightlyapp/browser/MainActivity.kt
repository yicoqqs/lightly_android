package io.lightlyapp.browser

import android.Manifest
import android.os.Environment
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Intent
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.os.StatFs
import android.provider.OpenableColumns
import android.provider.Settings
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import androidx.core.content.IntentCompat
import java.io.ByteArrayOutputStream
import java.io.File
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    companion object {
        const val SHOW_DOWNLOADS = "io.lightlyapp.browser.SHOW_DOWNLOADS"
        const val STOP_CAST = "io.lightlyapp.browser.STOP_CAST"
        private const val SAVE_PHOTO_PERMISSION = 4122
        private const val PICK_PARTIAL = 4115
        private const val PICK_LIVE_TV_PLAYLIST = 4113
    }

    private var quarkLogin: QuarkLogin? = null
    private var videoWebSessions: VideoWebSessions? = null
    private var browserCredentialVault: BrowserCredentialVault? = null
    private val webFullscreen = WebFullscreen(this)
    private var partialDirectory: String? = null
    private var downloadFilePicker: MethodChannel.Result? = null
    private var pendingPhotoSave: Pair<() -> Unit, MethodChannel.Result>? = null
    private var pendingVideoAccess: MethodChannel.Result? = null
    private var scanResult: MethodChannel.Result? = null
    private var mediaResult: MethodChannel.Result? = null
    private var localVideoPicker: MethodChannel.Result? = null
    private val liveTvChecks = LiveTvPlaybackChecks(this)
    private val castDocuments = lazy { CastDocuments(this, ::verifiedVideoDocument) }
    private val castSdr by lazy { CastSdr(applicationContext) }
    private val directPublicDownloadRoot: File? by lazy {
        if (Build.VERSION.SDK_INT < 30) null
        else File(publicDownloadPath()).takeIf(PublicDownloads::supportsDirectWrites)
    }
    private var downloadsChannel: MethodChannel? = null
    private var quickTransfer: QuickTransfer? = null
    private var searchKeyboardMotion: SearchKeyboardMotion? = null
    private var downloadNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var castMulticastLock: WifiManager.MulticastLock? = null
    private val incomingLinks = ArrayDeque<String>()
    private val incomingPages = ArrayDeque<String>()
    private val incomingVideos = ArrayDeque<Map<String, Any>>()
    private var incomingSharedFiles: List<String>? = null
    private var downloadsRequested = false
    private val browserPreferences by lazy { getSharedPreferences("mobile-browser", MODE_PRIVATE) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) handleIncoming(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncoming(intent)
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        webFullscreen.updateLayout()
    }

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun onBackPressed() {
        if (!webFullscreen.exitFromBack()) super.onBackPressed()
    }

    private fun handleIncoming(intent: Intent) {
        when (intent.action) {
            SHOW_DOWNLOADS -> {
                downloadsRequested = true
                downloadsChannel?.invokeMethod("downloadsRequested", null)
            }
            STOP_CAST -> downloadsChannel?.invokeMethod("stopCast", null)
            Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE -> {
                val files = sharedFileUris(intent)
                if (files != null) {
                    webFullscreen.exitFromBack()
                    incomingSharedFiles = files
                    downloadsChannel?.invokeMethod("sharedFilesAvailable", null)
                    return
                }
                val link = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim()
                if (!link.isNullOrEmpty() && link.length <= 32768) {
                    if (incomingLinks.size >= 8) incomingLinks.removeFirst()
                    incomingLinks.addLast(link)
                    downloadsChannel?.invokeMethod("linksAvailable", null)
                }
            }
            Intent.ACTION_VIEW -> {
                val page = webAddress(intent.dataString)
                if (page != null) {
                    if (incomingPages.size >= 8) incomingPages.removeFirst()
                    incomingPages.addLast(page.toString())
                    downloadsChannel?.invokeMethod("pagesAvailable", null)
                    return
                }
                val uri = intent.data?.takeIf { it.scheme == "content" } ?: return
                val mime = intent.type ?: contentResolver.getType(uri) ?: return
                previewMedia(uri, mime, displayName(uri))
            }
        }
    }

    private fun sharedFileUris(intent: Intent): List<String>? = runCatching {
        val multiple = intent.action == Intent.ACTION_SEND_MULTIPLE
        val streams = if (multiple) {
            IntentCompat.getParcelableArrayListExtra(intent, Intent.EXTRA_STREAM, Uri::class.java).orEmpty()
        } else {
            listOfNotNull(IntentCompat.getParcelableExtra(intent, Intent.EXTRA_STREAM, Uri::class.java))
        }
        val uris = streams.ifEmpty {
            intent.clipData?.let { clip ->
                (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
            }.orEmpty()
        }.distinct()
        when {
            uris.size > QuickTransferProtocol.maxEntries -> emptyList()
            uris.isNotEmpty() -> uris.map(Uri::toString)
            multiple || intent.hasExtra(Intent.EXTRA_STREAM) -> emptyList()
            else -> null
        }
    }.getOrElse { emptyList() }

    private fun displayName(uri: Uri): String? = runCatching {
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null }
    }.getOrNull()

    private fun mediaIntent(uri: Uri, mime: String, title: String?, position: Int = 0) =
        Intent(this, MobileMediaActivity::class.java).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            putExtra("title", title)
            putExtra("positionMs", position)
        }

    private fun downloadRoots() = listOfNotNull(
        getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), filesDir.resolve("Downloads"),
        if (Build.VERSION.SDK_INT >= 30) File(publicDownloadPath()) else null,
    ).map(File::getCanonicalFile)

    private fun verifiedDownload(path: String?, roots: List<File> = downloadRoots()): File {
        val file = File(requireNotNull(path)).canonicalFile
        require(file.isFile && roots.any { file.path.startsWith(it.path + File.separator) })
        return file
    }

    private fun verifiedStorageDocument(uri: Uri): Uri {
        val isPublic = Build.VERSION.SDK_INT >= 29 && PublicDownloads.isFileUri(uri)
        require(isPublic || DownloadDocuments.isGranted(contentResolver, uri, write = false))
        return uri
    }

    private fun verifiedVideoDocument(uri: Uri): Uri {
        require(uri.scheme == "content")
        // MediaStore enforces the user's video permission (including partial access).
        if (Build.VERSION.SDK_INT >= 29 && PublicDownloads.isVideoUri(uri)) {
            requireNotNull(contentResolver.openFileDescriptor(uri, "r")).close()
            return uri
        }
        // Our FileProvider restricts access to its configured download roots.
        if (uri.authority == "$packageName.download_files") return uri
        if (checkUriPermission(uri, android.os.Process.myPid(), android.os.Process.myUid(),
                Intent.FLAG_GRANT_READ_URI_PERMISSION) == PackageManager.PERMISSION_GRANTED) return uri
        return verifiedStorageDocument(uri)
    }

    @Suppress("DEPRECATION")
    private fun publicDownloadPath(): String =
        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS).absolutePath

    private fun queueVideo(source: String, name: String?, documents: List<Pair<Uri, String>>? = null) {
        if (incomingVideos.size >= 8) incomingVideos.removeFirst()
        incomingVideos.addLast(buildMap {
            put("source", source)
            put("name", name ?: getString(R.string.video_playback))
            if (documents != null) put("documents", documents.map { (uri, title) ->
                mapOf("uri" to uri.toString(), "name" to title)
            })
        })
        MobileMediaActivity.playlistChannel?.invokeMethod("videoAvailable", null)
    }

    private fun previewMedia(uri: Uri, mime: String, name: String?, source: String = uri.toString()): Boolean {
        when {
            mime == "application/pdf" -> startActivity(mediaIntent(uri, mime, name))
            mime.startsWith("video/") -> queueVideo(source, name)
            else -> return false
        }
        return true
    }

    private fun openStorageFile(uri: Uri, mime: String, name: String?, share: Boolean, source: String = uri.toString()) {
        if (!share && previewMedia(uri, mime, name, source)) return
        if (!share) {
            try {
                startActivity(Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(uri, mime)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                })
                return
            } catch (_: android.content.ActivityNotFoundException) {
                // Offer a share target when no app can open this file type.
            }
        }
        startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
            type = mime
            putExtra(Intent.EXTRA_STREAM, uri)
            clipData = android.content.ClipData.newRawUri(name ?: getString(R.string.file), uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }, getString(R.string.share_file)))
    }

    private fun hasDownloadWifi(): Boolean {
        val manager = getSystemService(ConnectivityManager::class.java)
        val network = manager.activeNetwork ?: return false
        return manager.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
    }

    private fun setCastDiscoveryEnabled(enabled: Boolean) {
        if (!enabled) {
            castMulticastLock?.release()
            castMulticastLock = null
        } else if (castMulticastLock == null) {
            val wifi = applicationContext.getSystemService(WifiManager::class.java)
            castMulticastLock = wifi?.createMulticastLock("lightly-dlna")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }
    }

    private fun requestDownloadNotifications(explicit: Boolean) {
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
        val preferences = getSharedPreferences("download-notices", MODE_PRIVATE)
        if (!explicit && preferences.getBoolean("requested", false)) return
        preferences.edit().putBoolean("requested", true).apply()
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 4120)
    }

    private fun notifyDownloadComplete(name: String, taskId: String): Boolean {
        val manager = getSystemService(NotificationManager::class.java)
        if (!manager.areNotificationsEnabled()) return false
        val channel = "download_completed"
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(NotificationChannel(channel, getString(R.string.download_complete), NotificationManager.IMPORTANCE_DEFAULT))
            if (manager.getNotificationChannel(channel).importance == NotificationManager.IMPORTANCE_NONE) return false
        }
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java)
            .setAction(SHOW_DOWNLOADS)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE)
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, channel)
            else @Suppress("DEPRECATION") Notification.Builder(this)
        manager.notify(taskId, 4121, builder
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setContentTitle(getString(R.string.download_complete))
            .setContentText(name)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setContentIntent(open)
            .setAutoCancel(true)
            .build())
        return true
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        searchKeyboardMotion = SearchKeyboardMotion(this, flutterEngine.dartExecutor.binaryMessenger)
        quickTransfer = QuickTransfer(this, flutterEngine.dartExecutor.binaryMessenger, playVideo = { uri, name, documents ->
            queueVideo(uri.toString(), name, documents)
        }) {
            directPublicDownloadRoot?.resolve("lightly/Transfers")
        }
        MobileMediaActivity.playlistChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/video_playlist").apply {
                setMethodCallHandler { call, result ->
                    if (call.method == "takeVideoRequest") result.success(incomingVideos.removeFirstOrNull())
                    else result.notImplemented()
                }
            }
        MobileMediaActivity.livePlaylistChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/live_tv_playlist")
        browserCredentialVault = BrowserCredentialVault(applicationContext, flutterEngine.dartExecutor.binaryMessenger)
        flutterEngine.platformViewsController.registry.registerViewFactory(
            "clear_download/mobile_browser",
            MobileBrowserFactory(flutterEngine.dartExecutor.binaryMessenger, webFullscreen),
        )
        val login = QuarkLogin(this)
        val video = VideoWebSessions(this)
        quarkLogin = login
        videoWebSessions = video
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/quark_login")
            .setMethodCallHandler { call, result ->
                if (!video.handleLogin(call, result)) login.handle(call, result)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/douyin")
            .setMethodCallHandler(video::handleResolver)
        downloadsChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/android_downloads")
        downloadsChannel?.setMethodCallHandler { call, result ->
                if (call.method == "paths") {
                    result.success(buildMap {
                        put("files", filesDir.absolutePath)
                        put("downloads", (getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS)
                            ?: filesDir.resolve("Downloads")).absolutePath)
                        put("nativeLibraries", applicationInfo.nativeLibraryDir)
                        if (Build.VERSION.SDK_INT >= 29) put("publicDownloads", publicDownloadPath())
                        directPublicDownloadRoot?.let { put("directPublicDownloads", it.absolutePath) }
                    })
                } else if (call.method == "openXunleiShare") {
                    val id = call.argument<String>("id")
                    val passcode = call.argument<String>("passcode").orEmpty()
                    if (id == null || !id.matches(Regex("[A-Za-z0-9_-]+")) ||
                        !passcode.matches(Regex("[A-Za-z0-9]*"))) {
                        result.error("invalid_xunlei_share", null, null)
                        return@setMethodCallHandler
                    }
                    val url = Uri.Builder().scheme("https").authority("pan.xunlei.com")
                        .appendPath("s").appendPath(id)
                        .apply { if (passcode.isNotEmpty()) appendQueryParameter("pwd", passcode) }
                        .build()
                    val view = Intent(Intent.ACTION_VIEW, url).addCategory(Intent.CATEGORY_BROWSABLE)
                    val chooser = Intent.createChooser(view, getString(R.string.open_xunlei_drive))
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                        // This activity also receives HTTPS links as a browser.
                        chooser.putExtra(Intent.EXTRA_EXCLUDE_COMPONENTS,
                            arrayOf(ComponentName(this, MainActivity::class.java)))
                    }
                    try {
                        startActivity(chooser)
                        result.success(null)
                    } catch (_: ActivityNotFoundException) {
                        result.error("xunlei_browser_unavailable", null, null)
                    }
                } else if (call.method == "saveBrowserImage") {
                    val bytes = call.argument<ByteArray>("bytes")
                    if (bytes != null) {
                        if (bytes.isEmpty() || bytes.size > BrowserPhotoAlbum.MAX_PAGE_IMAGE_BYTES) {
                            result.error("image_save_failed", null, null)
                        } else {
                            saveBrowserPhoto(result) { BrowserPhotoAlbum.save(applicationContext, bytes, it) }
                        }
                        return@setMethodCallHandler
                    }
                    val url = webAddress(call.argument<String>("url"))
                    if (url == null) {
                        result.error("image_save_failed", null, null)
                        return@setMethodCallHandler
                    }
                    val request = BrowserPhotoAlbum.Request(
                        url,
                        call.argument<String>("filename"),
                        webAddress(call.argument<String>("referer")),
                        call.argument<String>("userAgent")?.takeIf {
                            it.length <= 1024 && '\r' !in it && '\n' !in it
                        },
                    )
                    saveBrowserPhoto(result) { BrowserPhotoAlbum.save(applicationContext, request, it) }
                } else if (call.method == "requestLocalVideoAccess") {
                    val permission = if (Build.VERSION.SDK_INT >= 33)
                        Manifest.permission.READ_MEDIA_VIDEO else Manifest.permission.READ_EXTERNAL_STORAGE
                    val selected = Build.VERSION.SDK_INT >= 34 &&
                        checkSelfPermission(Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED) == PackageManager.PERMISSION_GRANTED
                    if (checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED || selected) {
                        result.success(null)
                    } else if (pendingVideoAccess != null) {
                        result.success(null)
                    } else {
                        pendingVideoAccess = result
                        requestPermissions(if (Build.VERSION.SDK_INT >= 34)
                            arrayOf(permission, Manifest.permission.READ_MEDIA_VISUAL_USER_SELECTED)
                            else arrayOf(permission), 4124)
                    }
                } else if (call.method == "listDownloadFolders" || call.method == "createDownloadFolder") {
                    Thread {
                        try {
                            val tree = call.argument<String>("treeUri")?.let(Uri::parse)
                            val data = if (call.method == "createDownloadFolder") {
                                val name = requireNotNull(call.argument<String>("name"))
                                DownloadDocuments.createFolder(contentResolver, requireNotNull(tree), name).toString()
                            } else if (tree != null) {
                                DownloadDocuments.entries(contentResolver, tree)
                            } else if (Build.VERSION.SDK_INT >= 29) {
                                PublicDownloads.entries(applicationContext, call.argument<String>("relative").orEmpty(),
                                    call.argument<Boolean>("includeVideos") == true)
                            } else emptyList<Map<String, Any>>()
                            runOnUiThread { result.success(data) }
                        } catch (_: Exception) {
                            runOnUiThread { result.error("download_directory_failed", getString(R.string.could_not_access_this_folder), null) }
                        }
                    }.start()
                } else if (call.method == "manageStorageDocument") {
                    Thread {
                        try {
                            val uri = Uri.parse(requireNotNull(call.argument<String>("uri")))
                            val operation = requireNotNull(call.argument<String>("operation"))
                            val name = call.argument<String>("name")
                            require(name == null || (name.isNotBlank() && name != "." && name != ".." &&
                                '/' !in name && '\\' !in name && '\u0000' !in name))
                            val updated = if (Build.VERSION.SDK_INT >= 29 && PublicDownloads.isFileUri(uri)) {
                                PublicDownloads.manageFile(applicationContext, uri, operation, name,
                                    call.argument<String>("relative"))
                            } else {
                                DownloadDocuments.manage(contentResolver, operation, uri, name,
                                    call.argument<String>("sourceParent")?.let(Uri::parse),
                                    call.argument<String>("destination")?.let(Uri::parse))
                            }
                            runOnUiThread { result.success(updated?.toString()) }
                        } catch (_: Exception) {
                            runOnUiThread { result.error("storage_operation_failed", getString(R.string.could_not_change_this_file_or), null) }
                        }
                    }.start()
                } else if (call.method == "openStorageDocument") {
                    try {
                        val uri = verifiedStorageDocument(Uri.parse(requireNotNull(call.argument<String>("uri"))))
                        val mime = contentResolver.getType(uri) ?: "application/octet-stream"
                        openStorageFile(uri, mime, call.argument<String>("name"), call.argument<Boolean>("share") == true)
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("file_unavailable", getString(R.string.could_not_open_or_share_this), null)
                    }
                } else if (call.method == "savePublicDownloads" || call.method == "forgetPublicDownloads") {
                    if (Build.VERSION.SDK_INT < 29) {
                        result.error("unsupported", getString(R.string.the_phone_download_folder_requires_android), null)
                        return@setMethodCallHandler
                    }
                    val saving = call.method == "savePublicDownloads"
                    val app = applicationContext
                    PublicDownloads.enqueue {
                        try {
                            val task = requireNotNull(call.argument<String>("task"))
                            if (saving) {
                                val roots = downloadRoots()
                                val files = requireNotNull(call.argument<List<String>>("paths"))
                                    .map { verifiedDownload(it, roots) }
                                require(files.isNotEmpty())
                                val relative = call.argument<String>("relative").orEmpty()
                                val tree = call.argument<String>("treeUri")?.let(Uri::parse)
                                PublicDownloads.save(app, task, files, roots, relative, tree)
                            } else {
                                PublicDownloads.forget(app, task, call.argument<Boolean>("delete") == true)
                            }
                            runOnUiThread { result.success(null) }
                        } catch (_: Exception) {
                            runOnUiThread {
                                result.error("public_download_failed",
                                    if (saving) getString(R.string.could_not_save_to_the_selected) else getString(R.string.could_not_delete_files_from_phone), null)
                            }
                        }
                    }
                } else if (call.method == "downloadOnWifi") {
                    result.success(hasDownloadWifi())
                } else if (call.method == "setCastDiscoveryEnabled") {
                    runCatching { setCastDiscoveryEnabled(call.argument<Boolean>("enabled") == true) }
                    result.success(null)
                } else if (call.method == "requestDownloadNotifications") {
                    requestDownloadNotifications(call.argument<Boolean>("explicit") == true)
                    result.success(null)
                } else if (call.method == "indexPublicDownloads") {
                    val root = directPublicDownloadRoot?.canonicalFile
                    val paths = if (root == null) emptyList() else
                        call.argument<List<String>>("paths").orEmpty().mapNotNull { path ->
                            runCatching { verifiedDownload(path, listOf(root)).path }.getOrNull()
                        }
                    if (paths.isNotEmpty()) {
                        android.media.MediaScannerConnection.scanFile(applicationContext, paths.toTypedArray(), null, null)
                    }
                    result.success(null)
                } else if (call.method == "notifyDownloadComplete") {
                    result.success(notifyDownloadComplete(
                        call.argument<String>("name") ?: getString(R.string.file),
                        call.argument<String>("id") ?: "latest",
                    ))
                } else if (call.method == "remuxDownloadVideo") {
                    try {
                        val paths = requireNotNull(call.argument<List<String>>("inputs"))
                        val durations = requireNotNull(call.argument<List<Number>>("durationsUs"))
                        require(paths.isNotEmpty() && paths.size == durations.size)
                        val roots = downloadRoots()
                        val folder = requireNotNull(verifiedDownload(paths.first(), roots).parentFile)
                        require(folder.name.startsWith(".lightly-hls-"))
                        val periods = paths.mapIndexed { index, path ->
                            val file = verifiedDownload(path, roots)
                            require(file.parentFile == folder && file.name == "period-$index.ts")
                            file to durations[index].toLong().also { require(it >= 0) }
                        }
                        val output = File(folder, "converted.mp4")
                        require(!output.exists())
                        Thread {
                            try {
                                remuxDownloadVideo(periods, output)
                                runOnUiThread { result.success(output.path) }
                            } catch (_: Exception) {
                                runOnUiThread { result.error("remux_failed", getString(R.string.the_video_or_audio_format_cannot), null) }
                            }
                        }.start()
                    } catch (_: Exception) {
                        result.error("invalid_input", getString(R.string.could_not_read_video_segments), null)
                    }
                } else if (call.method == "downloadStorage") {
                    val directory = getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS) ?: filesDir
                    try {
                        val stats = StatFs(directory.path)
                        result.success(mapOf("free" to stats.availableBytes, "total" to stats.totalBytes))
                    } catch (_: IllegalArgumentException) {
                        result.success(null)
                    }
                } else if (call.method == "pickPartial" || call.method == "pickTorrent" || call.method == "pickLiveTvPlaylist") {
                    val playlist = call.method == "pickLiveTvPlaylist"
                    if (downloadFilePicker != null) {
                        result.error("busy", getString(if (playlist) R.string.file_picker_opened else R.string.selecting_a_torrent), null)
                        return@setMethodCallHandler
                    }
                    partialDirectory = call.argument<String>("directory").takeIf { call.method == "pickPartial" }
                    downloadFilePicker = result
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            if (playlist || partialDirectory != null) putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                        }, if (partialDirectory != null) PICK_PARTIAL else if (playlist) PICK_LIVE_TV_PLAYLIST else 4102)
                    } catch (_: android.content.ActivityNotFoundException) {
                        downloadFilePicker = null
                        result.error("picker_unavailable", getString(R.string.could_not_open_the_file_picker), null)
                    }
                } else if (call.method == "takeIncomingLink") {
                    result.success(incomingLinks.removeFirstOrNull())
                } else if (call.method == "takeIncomingPage") {
                    result.success(incomingPages.removeFirstOrNull())
                } else if (call.method == "takeIncomingSharedFiles") {
                    val files = incomingSharedFiles
                    incomingSharedFiles = null
                    result.success(files)
                } else if (call.method == "takeDownloadsRequest") {
                    val requested = downloadsRequested
                    downloadsRequested = false
                    result.success(requested)
                } else if (call.method == "readBrowserData") {
                    if (browserPreferences.contains("tabs")) {
                        browserPreferences.edit().remove("tabs").apply()
                    }
                    result.success(browserPreferences.all.filterKeys {
                        it in setOf("bookmarks", "history", "searchEngine", "searchHistory")
                    } + ("legacyDesktopSites" to browserPreferences.getStringSet("desktopSites", emptySet()).orEmpty().toList()))
                } else if (call.method == "clearLegacyDesktopSites") {
                    if (browserPreferences.edit().remove("desktopSites").commit()) result.success(null)
                    else result.error("browser_data", getString(R.string.could_not_clear_legacy_site_preferences), null)
                } else if (call.method == "saveBrowserData") {
                    val edit = browserPreferences.edit()
                    for (key in listOf("bookmarks", "history", "searchEngine", "searchHistory")) {
                        call.argument<String>(key)?.let { edit.putString(key, it) }
                    }
                    if (call.argument<Boolean>("commit") == true) {
                        if (edit.commit()) result.success(null)
                        else result.error("browser_data", null, null)
                    } else {
                        edit.apply()
                        result.success(null)
                    }
                } else if (call.method == "clearBrowserData") {
                    val edit = browserPreferences.edit().remove("bookmarks")
                    if (call.argument<Boolean>("history") == true) {
                        edit.remove("history").remove("searchHistory").remove("desktopSites")
                    }
                    if (edit.commit()) result.success(null)
                    else result.error("browser_data", getString(R.string.could_not_clear_local_browsing_data), null)
                } else if (call.method == "sharePage") {
                    val url = webAddress(call.argument<String>("url"))
                    if (url == null) {
                        result.error("invalid_url", getString(R.string.could_not_share_this_page), null)
                    } else {
                        startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply {
                            type = "text/plain"
                            putExtra(Intent.EXTRA_TEXT, url.toString())
                        }, getString(R.string.share_page)))
                        result.success(null)
                    }
                } else if (call.method == "setBackgroundDownload") {
                    try {
                        val intent = Intent(this, DownloadForegroundService::class.java)
                        if (call.argument<Boolean>("active") == true) {
                            if (android.os.Build.VERSION.SDK_INT >= 26) startForegroundService(intent)
                            else startService(intent)
                        } else {
                            stopService(intent)
                        }
                        result.success(null)
                    } catch (_: IllegalStateException) {
                        result.error("background_denied", getString(R.string.android_could_not_start_background_downloads), null)
                    }
                } else if (call.method == "setBackgroundCast") {
                    val intent = Intent(this, CastForegroundService::class.java)
                    val title = call.argument<String>("title")
                    try {
                        if (title == null) {
                            stopService(intent)
                        } else {
                            intent.putExtra("title", title)
                            if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent)
                            else startService(intent)
                        }
                        result.success(null)
                    } catch (_: RuntimeException) {
                        result.error("cast_background_denied", getString(R.string.android_could_not_start_background_casting), null)
                    }
                } else if (call.method == "isCastBatteryOptimized") {
                    val power = getSystemService(PowerManager::class.java)
                    result.success(!power.isIgnoringBatteryOptimizations(packageName))
                } else if (call.method == "castPowerTrace") {
                    result.success(CastForegroundService.diagnostics(this))
                } else if (call.method == "openCastBatterySettings") {
                    try {
                        startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                        result.success(null)
                    } catch (_: android.content.ActivityNotFoundException) {
                        result.error("cast_battery_settings", getString(R.string.search_for_battery_optimization_in_android), null)
                    } catch (_: SecurityException) {
                        result.error("cast_battery_settings", getString(R.string.search_for_battery_optimization_in_android), null)
                    }
                } else if (call.method == "scanQrCode") {
                    if (scanResult != null) {
                        result.error("busy", getString(R.string.qr_scanner_opened), null)
                        return@setMethodCallHandler
                    }
                    scanResult = result
                    try {
                        startActivityForResult(Intent(this, QrScanActivity::class.java), 4108)
                    } catch (_: android.content.ActivityNotFoundException) {
                        scanResult = null
                        result.error("scanner_unavailable", getString(R.string.could_not_open_the_qr_scanner), null)
                    }
                } else if (call.method == "pickMedia") {
                    try {
                        startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "*/*"
                            putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("application/pdf", "video/*"))
                        }, 4104)
                        result.success(null)
                    } catch (_: android.content.ActivityNotFoundException) {
                        result.error("picker_unavailable", getString(R.string.could_not_open_the_file_picker), null)
                    }
                } else if (call.method == "pickLocalVideos" || call.method == "pickLocalVideoFolder") {
                    if (localVideoPicker != null) {
                        result.error("busy", getString(R.string.file_picker_opened), null)
                        return@setMethodCallHandler
                    }
                    val folder = call.method == "pickLocalVideoFolder"
                    localVideoPicker = result
                    try {
                        startActivityForResult(Intent(if (folder) Intent.ACTION_OPEN_DOCUMENT_TREE
                            else Intent.ACTION_OPEN_DOCUMENT).apply {
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            putExtra(Intent.EXTRA_LOCAL_ONLY, true)
                            if (folder) {
                                addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                            } else {
                                addCategory(Intent.CATEGORY_OPENABLE)
                                type = "video/*"
                                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
                            }
                        }, if (folder) 4110 else 4109)
                    } catch (_: ActivityNotFoundException) {
                        localVideoPicker = null
                        result.error("picker_unavailable", getString(R.string.could_not_open_the_file_picker), null)
                    }
                } else if (call.method in CastDocuments.methods) {
                    castDocuments.value.handle(call, result)
                } else if (call.method in CastSdr.methods) {
                    castSdr.handle(call, result)
                } else if (call.method == "readCastVideoFormat") {
                    val uri = webAddress(call.argument<String>("source"))
                    if (uri == null) {
                        result.success(null)
                    } else {
                        readCastVideoFormat(applicationContext, uri, call.argument<Boolean>("hls") == true) {
                            result.success(it)
                        }
                    }
                } else if (call.method == "checkLiveTv") {
                    val uri = webAddress(call.argument<String>("source"))
                    if (uri == null) result.success("unverified")
                    else liveTvChecks.check(uri, call.argument<Boolean>("quick") == true) { result.success(it) }
                } else if (call.method == "cancelLiveTvChecks") {
                    liveTvChecks.cancel()
                    result.success(null)
                } else if (call.method == "playMedia" || call.method == "playLiveTv") {
                    if (mediaResult != null) {
                        result.error("busy", getString(R.string.player_opened), null)
                        return@setMethodCallHandler
                    }
                    try {
                        val source = requireNotNull(call.argument<String>("source"))
                        val parsed = Uri.parse(source)
                        val live = call.method == "playLiveTv"
                        val uri = when {
                            live -> requireNotNull(webAddress(source))
                            parsed.scheme == "content" -> verifiedVideoDocument(parsed)
                            parsed.scheme == "http" && parsed.host == "127.0.0.1" &&
                                parsed.path?.startsWith("/preview/") == true -> parsed
                            else -> Uri.fromFile(verifiedDownload(source))
                        }
                        mediaResult = result
                        val playback = mediaIntent(uri, "video/*",
                            call.argument<String>("title"), call.argument<Int>("positionMs") ?: 0)
                            .putExtra("playbackUrl", call.argument<String>("playbackUrl"))
                            .putExtra("playlistId", call.argument<Int>("playlistId") ?: -1)
                            .putExtra("playlistDirectory", call.argument<String>("playlistDirectory"))
                            .putExtra("liveTv", live)
                            .putExtra("playing", call.argument<Boolean>("playing") ?: true)
                        startActivityForResult(playback, 4105)
                    } catch (_: Exception) {
                        mediaResult = null
                        result.error("file_unavailable", getString(R.string.could_not_open_this_video), null)
                    }
                } else if (call.method == "openDownload" || call.method == "shareDownload") {
                    try {
                        val file = verifiedDownload(call.argument<String>("path"))
                        val uri = FileProvider.getUriForFile(this, "$packageName.download_files", file)
                        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(file.extension.lowercase())
                            ?: "application/octet-stream"
                        openStorageFile(uri, mime, file.name, call.method == "shareDownload", source = file.path)
                        result.success(null)
                    } catch (_: Exception) {
                        result.error("file_unavailable", getString(R.string.could_not_open_the_download), null)
                    }
                } else {
                    result.notImplemented()
                }
            }
        val networkManager = getSystemService(ConnectivityManager::class.java)
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) = notifyNetworkChange()
            override fun onLost(network: Network) = notifyNetworkChange()
            private fun notifyNetworkChange() = runOnUiThread {
                downloadsChannel?.invokeMethod("downloadNetworkChanged", null)
            }
        }
        try {
            networkManager.registerDefaultNetworkCallback(callback)
            downloadNetworkCallback = callback
        } catch (_: RuntimeException) {
            // The periodic download refresh still checks the active transport.
        }
    }

    @Deprecated("Uses the activity result callback supported by FlutterActivity")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (quickTransfer?.activityResult(requestCode, resultCode, data) == true) return
        when (requestCode) {
            4109, 4110 -> {
                val result = localVideoPicker ?: return
                localVideoPicker = null
                if (resultCode != Activity.RESULT_OK || data == null) {
                    result.success(null)
                    return
                }
                try {
                    if (requestCode == 4110) {
                        val tree = verifiedVideoDocument(requireNotNull(data.data))
                        val grantedWrite = data.flags and Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                        contentResolver.takePersistableUriPermission(tree, Intent.FLAG_GRANT_READ_URI_PERMISSION or grantedWrite)
                        result.success(mapOf("uri" to tree.toString(),
                            "label" to DownloadDocuments.label(this, tree)))
                    } else {
                        val uris = buildSet {
                            data.data?.let(::add)
                            data.clipData?.let { clip ->
                                repeat(clip.itemCount) { index -> clip.getItemAt(index).uri?.let(::add) }
                            }
                        }
                        result.success(uris.map { uri ->
                            verifiedVideoDocument(uri)
                            mapOf("uri" to uri.toString(), "name" to (displayName(uri) ?: getString(R.string.video)))
                        })
                    }
                } catch (_: Exception) {
                    result.error("file_unavailable", getString(R.string.could_not_read_the_selected_video), null)
                }
                return
            }
            4108 -> {
                val result = scanResult
                scanResult = null
                result?.success(if (resultCode == Activity.RESULT_OK) {
                    data?.getStringExtra(QrScanActivity.RESULT_TEXT)
                } else null)
                return
            }
            4104 -> {
                val uri = data?.data ?: return
                if (resultCode != Activity.RESULT_OK || uri.scheme != "content") return
                val mime = contentResolver.getType(uri) ?: return
                previewMedia(uri, mime, displayName(uri))
                return
            }
            4105 -> {
                val result = mediaResult
                mediaResult = null
                result?.success(if (resultCode == Activity.RESULT_OK && data != null) buildMap {
                    put("positionMs", data.getIntExtra("positionMs", 0))
                    put("playing", data.getBooleanExtra("playing", true))
                    put("cast", data.getBooleanExtra("cast", false))
                    data.getStringExtra("source")?.let { put("source", it) }
                } else null)
                return
            }
        }
        if (requestCode != PICK_PARTIAL && requestCode != 4102 && requestCode != PICK_LIVE_TV_PLAYLIST) return
        val directory = partialDirectory
        partialDirectory = null
        val playlist = requestCode == PICK_LIVE_TV_PLAYLIST
        val result = downloadFilePicker ?: return
        downloadFilePicker = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) {
            result.success(null)
            return
        }
        Thread {
            try {
                val name = contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)
                    ?.use { if (it.moveToFirst()) it.getString(0) else null }
                    ?: if (playlist) "playlist.m3u" else "download.torrent"
                if (requestCode == PICK_PARTIAL) {
                    require(name.endsWith(".clear-part", ignoreCase = true))
                    val copy = File.createTempFile(".lightly-import-", ".clear-part", File(requireNotNull(directory)))
                    try {
                        requireNotNull(contentResolver.openInputStream(uri)).use { input ->
                            copy.outputStream().use { output -> input.copyTo(output, 256 * 1024) }
                        }
                        runOnUiThread { result.success(copy.absolutePath) }
                    } catch (error: Exception) {
                        copy.delete()
                        throw error
                    }
                    return@Thread
                }
                val bytes = requireNotNull(contentResolver.openInputStream(uri)).use { input ->
                    val output = ByteArrayOutputStream()
                    val buffer = ByteArray(8192)
                    while (true) {
                        val read = input.read(buffer)
                        if (read < 0) break
                        require(output.size() + read <= 4 * 1024 * 1024)
                        output.write(buffer, 0, read)
                    }
                    output.toByteArray()
                }
                runOnUiThread { result.success(mapOf("name" to name, "bytes" to bytes)) }
            } catch (_: Exception) {
                runOnUiThread {
                    if (requestCode == PICK_PARTIAL) result.error("partial_unreadable", "请选择可读取的 .clear-part 文件，并检查剩余空间", null)
                    else if (playlist) result.error("playlist_unreadable", null, null)
                    else result.error("torrent_unreadable", getString(R.string.could_not_read_the_torrent), null)
                }
            }
        }.start()
    }

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        quickTransfer?.permissionResult(requestCode)
        if (requestCode == 4124) {
            pendingVideoAccess?.success(null)
            pendingVideoAccess = null
        }
        if (requestCode == SAVE_PHOTO_PERMISSION) {
            val (write, result) = pendingPhotoSave ?: return
            pendingPhotoSave = null
            if (grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED) write()
            else result.error("image_album_permission", null, null)
        }
    }

    @Suppress("DEPRECATION")
    private fun saveBrowserPhoto(result: MethodChannel.Result, enqueue: ((Boolean) -> Unit) -> Unit) {
        val write = {
            enqueue { saved ->
                runOnUiThread {
                    if (saved) result.success(null)
                    else result.error("image_save_failed", null, null)
                }
            }
        }
        if (Build.VERSION.SDK_INT < 29 &&
            checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) != PackageManager.PERMISSION_GRANTED) {
            if (pendingPhotoSave != null) {
                result.error("image_album_permission", null, null)
                return
            }
            pendingPhotoSave = write to result
            requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), SAVE_PHOTO_PERMISSION)
            return
        }
        write()
    }

    override fun onResume() {
        super.onResume()
        quickTransfer?.recoverDirectHotspot()
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        pendingVideoAccess?.success(null)
        pendingVideoAccess = null
        liveTvChecks.cancel()
        searchKeyboardMotion?.close()
        searchKeyboardMotion = null
        pendingPhotoSave?.second?.error("image_save_failed", null, null)
        pendingPhotoSave = null
        quickTransfer?.close()
        quickTransfer = null
        if (castDocuments.isInitialized()) castDocuments.value.close()
        castSdr.close()
        MobileMediaActivity.playlistChannel?.setMethodCallHandler(null)
        MobileMediaActivity.playlistChannel = null
        MobileMediaActivity.livePlaylistChannel = null
        webFullscreen.close()
        setCastDiscoveryEnabled(false)
        stopService(Intent(this, CastForegroundService::class.java))
        downloadNetworkCallback?.let {
            getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(it)
        }
        downloadNetworkCallback = null
        scanResult?.success(null)
        scanResult = null
        downloadFilePicker?.success(null)
        downloadFilePicker = null
        mediaResult?.success(null)
        mediaResult = null
        downloadsChannel?.setMethodCallHandler(null)
        downloadsChannel = null
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/quark_login")
            .setMethodCallHandler(null)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "clear_download/douyin")
            .setMethodCallHandler(null)
        videoWebSessions?.close()
        videoWebSessions = null
        browserCredentialVault?.close()
        browserCredentialVault = null
        quarkLogin?.close()
        quarkLogin = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
