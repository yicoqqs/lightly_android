package io.lightlyapp.browser

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.media.MediaMetadataRetriever
import android.net.Network
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.Settings
import android.system.ErrnoException
import android.system.OsConstants
import android.util.Log
import android.util.Size
import android.view.WindowManager
import androidx.core.content.FileProvider
import com.google.zxing.BarcodeFormat
import com.google.zxing.EncodeHintType
import com.google.zxing.qrcode.QRCodeWriter
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.File
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.net.SocketException
import java.net.SocketTimeoutException
import java.security.MessageDigest
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicReference
import javax.net.ssl.SSLServerSocket
import javax.net.ssl.SSLSocket
import javax.net.ssl.SSLException

internal class QuickTransfer(
    private val activity: Activity,
    messenger: BinaryMessenger,
    private val playVideo: (Uri, String, List<Pair<Uri, String>>) -> Unit,
    private val defaultFolder: () -> File?,
) : Closeable {
    private val network = QuickTransferNetwork(activity)
    private val storage = QuickTransferStorage(activity.applicationContext)
    private val history = QuickTransferHistory(activity.applicationContext)
    private val preferences = activity.getSharedPreferences("quick_transfer", Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())
    private val workers = Executors.newCachedThreadPool()
    init {
        workers.execute { storage.recoverOverwrites() }
    }
    private val mediaWorkers = Executors.newFixedThreadPool(2)
    private val methods = MethodChannel(messenger, "lightly/quick_transfer")
    private val events = EventChannel(messenger, "lightly/quick_transfer/events")
    private var sink: EventChannel.EventSink? = null
    private var current: Map<String, Any?> = mapOf("status" to "idle")
    private var sendDraft: Map<String, Any?> = mapOf("status" to "idle")
    private var readingSources: QuickTransferRun? = null
    @Volatile private var running: QuickTransferRun? = null
    @Volatile private var activeShare: QuickTransferSendSession? = null
    @Volatile private var sources = emptyList<QuickTransferStorage.Source>()
    private val pairing = AtomicReference<Choice<String>?>()
    private val destination = AtomicReference<ReceiveChoice?>()
    private val receiveConflicts = AtomicReference<ConflictChoice?>()
    private val incomingThumbnails = AtomicReference<IncomingThumbnails?>()
    private val hotspotSelection = AtomicReference<Choice<String>?>()
    private var pendingPermission: Pair<() -> Unit, () -> Unit>? = null
    private var radarHotspots = emptyMap<String, QuickTransferNetwork.RadarHotspot>()
    private val staleHotspots = ConcurrentHashMap<String, Long>()
    private data class Picker(
        val request: Int,
        val result: MethodChannel.Result?,
        val receipt: ReceiptFile?,
        val receiveChoice: ReceiveChoice?,
    )
    private data class ReceiptFile(val id: Long, val path: List<String>, val write: Boolean = false)
    private val archiveExtractionLock = Any()
    private var pendingPicker: Picker? = null
    private var pendingAlbumPermission: PendingAlbum? = null
    private var selectedReceiveFolder: ReceiveTarget.Folder? = null
    @Volatile private var sendFolder = preferences.getString(lastSendFolder, null)?.let(Uri::parse)
    private var sendFolderVisit = 0L
    private var downloadPreviews = emptySet<Uri>()
    private val downloadRoot = mapOf("name" to "Download", "folder" to true,
        "uri" to TransferDownloads.root.toString(), "parentNames" to emptyList<String>())
    private var sendCode: String? = null
    private var hotspotTicket: Ticket? = null
    private var pendingWifiSettings: (() -> Unit)? = null
    private var keepsScreenOn = false

    private data class Choice<T>(val job: QuickTransferRun, val future: CompletableFuture<T>)
    private data class ReceiveChoice(
        val job: QuickTransferRun,
        val entries: List<QuickTransferProtocol.Entry>,
        val future: CompletableFuture<ReceiveRequest>,
    )
    private data class ReceiveRequest(val target: ReceiveTarget, val indices: Set<Int>)
    private class ReceiveFailure(code: String, cause: Throwable, val sender: String) : IOException(code, cause)
    private data class ConflictChoice(
        val job: QuickTransferRun, val id: String, val allowed: Set<Int>, val future: CompletableFuture<Set<Int>>,
    )
    private data class PendingAlbum(
        val choice: ReceiveChoice, val request: ReceiveRequest, val result: MethodChannel.Result,
    )
    private sealed interface ReceiveTarget {
        data object Album : ReceiveTarget
        data class Folder(val uri: Uri, val label: String) : ReceiveTarget
    }

    private class IncomingThumbnails(val job: QuickTransferRun, val id: String, private val count: Int) : Closeable {
        data class Request(val index: Int, val result: MethodChannel.Result)
        private val requests = ArrayBlockingQueue<Request>(32)
        private var closed = false

        @Synchronized
        fun request(index: Int, result: MethodChannel.Result) {
            if (closed || job.closed || index !in 0 until count || !requests.offer(Request(index, result))) {
                result.success(null)
            }
        }

        fun next(remaining: Long): Request? = requests.poll(minOf(200, remaining), TimeUnit.MILLISECONDS)

        @Synchronized
        override fun close() {
            closed = true
            val pending = mutableListOf<Request>()
            requests.drainTo(pending)
            for (request in pending) request.result.success(null)
        }
    }

    private data class Ticket(
        val offer: QuickTransferProtocol.Offer,
        val ssid: String? = null,
        val password: String? = null,
        val wpa3: Boolean = false,
        val crossSubnetKey: String? = null,
    ) {
        fun json() = offer.announcement().put("host", offer.host.hostAddress).apply {
            if (ssid != null) put("ssid", ssid).put("password", password).put("wpa3", wpa3)
            if (crossSubnetKey != null) put("crossSubnetKey", crossSubnetKey)
        }
    }

    private data class SenderEndpoint(val listener: SSLServerSocket, val ticket: Ticket)

    init {
        events.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, sink: EventChannel.EventSink) {
                this@QuickTransfer.sink = sink
                sink.success(current)
                sink.success(mapOf("sendDraft" to sendDraft))
            }
            override fun onCancel(arguments: Any?) {
                sink = null
                reset()
            }
        })
        methods.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "pickSendAlbum" -> pick(ALBUM)
                    "pickDownloadFiles" -> {
                        pick(DOWNLOAD_FILES, result)
                        return@setMethodCallHandler
                    }
                    "openSendDownloads" -> {
                        result.success(downloadRoot)
                        return@setMethodCallHandler
                    }
                    "pickSendFolder" -> {
                        pick(SEND_FOLDER, result, ancestor = call.argument<Int>("ancestor"))
                        return@setMethodCallHandler
                    }
                    "currentSendFolder" -> {
                        val folder = readableSendFolder()
                        if (folder == null || preferences.getBoolean("send_download_root", false)) result.success(downloadRoot)
                        else query(result, "read_failed") { restoreSendFolder(folder) }
                        return@setMethodCallHandler
                    }
                    "listSendFolder" -> {
                        val folder = Uri.parse(requireNotNull(call.argument<String>("uri")))
                        if (TransferDownloads.contains(folder)) {
                            val visit = ++sendFolderVisit
                            query(result, "read_failed") {
                                val entries = storage.downloads.entries(folder)
                                main.post {
                                    if (sendFolderVisit == visit) {
                                        downloadPreviews = entries.filter { it["folder"] == false }
                                            .mapTo(mutableSetOf()) { Uri.parse(it["uri"] as String) }
                                        preferences.edit().putBoolean("send_download_root", true).apply()
                                    }
                                }
                                entries
                            }
                            return@setMethodCallHandler
                        }
                        val root = requireNotNull(readableSendFolder())
                        val ancestors = call.argument<List<String>>("ancestors").orEmpty().map(Uri::parse)
                        val path = ancestors + folder
                        require(path.first() == DownloadDocuments.document(root) && path.all { inSendTree(root, it) })
                        val visit = ++sendFolderVisit
                        query(result, "read_failed") {
                            val entries = DownloadDocuments.entries(activity.contentResolver, folder)
                            main.post {
                                if (sendFolderVisit == visit && sendFolder == root) {
                                    preferences.edit()
                                        .putBoolean("send_download_root", false)
                                        .putString(lastSendFolder, root.toString())
                                        .putString(lastSendPath, JSONArray(path.drop(1).map(Uri::toString)).toString())
                                        .apply()
                                }
                            }
                            entries
                        }
                        return@setMethodCallHandler
                    }
                    "readTransferThumbnail", "previewTransferImage", "playTransferVideo",
                    "previewTransferText", "extractTransferZip", "installTransferApk" -> {
                        val incoming = call.argument<String>("incomingId")
                        if (incoming != null && call.method == "readTransferThumbnail") {
                            val previews = incomingThumbnails.get()?.takeIf { it.job === running && it.id == incoming }
                            if (previews == null) result.success(null)
                            else previews.request(call.argument<Int>("index") ?: -1, result)
                        } else {
                            openMedia(call, result)
                        }
                        return@setMethodCallHandler
                    }
                    "locateTransferReceipt" -> {
                        pick(RECEIPT_FOLDER, result, ReceiptFile(
                            requireNotNull(call.argument<Number>("receiptId")).toLong(),
                            requireNotNull(call.argument<List<String>>("path")),
                            call.argument<Boolean>("write") == true,
                        ))
                        return@setMethodCallHandler
                    }
                    "addSendSources" -> {
                        val selections = requireNotNull(call.argument<List<Map<String, Any?>>>("entries"))
                        require(selections.size in 1..QuickTransferProtocol.maxEntries)
                        collectSources { selections.map {
                            QuickTransferStorage.Selection(
                                Uri.parse(requireNotNull(it["uri"] as? String)), it["folder"] == true)
                        } }
                    }
                    "replaceSharedSources" -> {
                        val uris = call.argument<List<String>>("uris").orEmpty()
                        collectSources(replace = true) {
                            require(uris.size in 1..QuickTransferProtocol.maxEntries)
                            uris.map { value ->
                                val uri = Uri.parse(value)
                                require(uri.scheme == "content" &&
                                    activity.checkUriPermission(uri, Process.myPid(), Process.myUid(),
                                        Intent.FLAG_GRANT_READ_URI_PERMISSION) == PackageManager.PERMISSION_GRANTED)
                                QuickTransferStorage.Selection(uri)
                            }
                        }
                    }
                    "addDownloadSources" -> {
                        val entries = requireNotNull(call.argument<List<Map<String, Any?>>>("entries"))
                        require(entries.size in 1..QuickTransferProtocol.maxEntries)
                        collectSources { entries.map(::downloadSelection) }
                    }
                    "removeSendItems" -> {
                        val paths = requireNotNull(call.argument<List<List<String>>>("paths")).toSet()
                        require(readingSources == null && sources.isNotEmpty())
                        sources = sources.filterNot { source ->
                            val path = source.entry.path
                            (1..path.size).any { path.subList(0, it) in paths }
                        }
                        publishSelection()
                    }
                    "receiveHistory" -> {
                        query(result, "history_failed") { history.receipts() }
                        return@setMethodCallHandler
                    }
                    "deleteReceiveHistory" -> {
                        val ids = requireNotNull(call.argument<List<Number>>("ids")).map { it.toLong() }.toSet()
                        query(result, "history_failed") {
                            history.deleteReceipts(ids)
                            history.receipts()
                        }
                        return@setMethodCallHandler
                    }
                    "receiveHistoryContents" -> {
                        val id = requireNotNull(call.argument<Number>("id")).toLong()
                        val path = requireNotNull(call.argument<List<String>>("path"))
                        query(result, "history_failed") { history.contents(id, path) }
                        return@setMethodCallHandler
                    }
                    "send" -> requestSend(call.argument<Boolean>("hotspot") == true,
                        call.argument<Boolean>("systemHotspotOnly") == true,
                        QuickTransferProtocol.pairingCode(call.argument<String>("pairingCode")))
                    "stopSharing" -> activeShare?.takeIf { it.job === running }?.let { share ->
                        share.finish()
                        share.job.close()
                    }
                    "removeReceiver" -> {
                        val shareId = requireNotNull(call.argument<String>("shareId"))
                        val id = requireNotNull(call.argument<Int>("id"))
                        if (current["shareId"] == shareId) {
                            activeShare?.takeIf { it.job === running }?.removeReceiver(id)
                        }
                    }
                    "search" -> startSearch()
                    "enableHotspotScan" -> enableHotspotScan()
                    "joinHotspot" -> radarHotspots[call.argument<String>("id")]?.let(::joinHotspot)
                    "connect" -> {
                        val value = requireNotNull(call.argument<String>("ticket"))
                        val ticket = parseTicket(value)
                        pendingWifiSettings = null
                        hotspotTicket = ticket.takeIf { it.ssid != null }
                        if (ticket.ssid != null) connectAutomatically(ticket)
                        else startReceiver(ticket, useHotspot = false)
                    }
                    "connectDiscoveredHotspot" -> hotspotSelection.get()?.takeIf { it.job === running }?.future
                        ?.complete(requireNotNull(call.argument<String>("id")))
                    "enableWifi" -> openWifiPanel()
                    "retryHotspot" -> hotspotTicket?.let(::connectAutomatically)
                    "wifiSettings" -> activity.startActivity(Intent(Settings.ACTION_WIFI_SETTINGS))
                    "connectManually" -> hotspotTicket?.let { startReceiver(it, useHotspot = false) }
                    "submitPairingCode" -> {
                        val code = QuickTransferProtocol.pairingCode(call.argument<String>("pairingCode"))
                            ?: throw IOException("invalid_pairing_code")
                        pairing.get()?.takeIf { it.job === running }?.future?.complete(code)
                    }
                    "receiveToAlbum" -> {
                        chooseAlbum(call.argument<List<Int>>("indices").orEmpty(), result)
                        return@setMethodCallHandler
                    }
                    "chooseDestination" -> activeDestination()?.let(::chooseReceiveFolder)
                    "receiveToFolder" -> acceptReceiveFolder(call.argument<List<Int>>("indices").orEmpty())
                    "resolveReceiveConflicts" -> {
                        val id = call.argument<String>("id")
                        val overwrite = call.argument<List<Int>>("overwrite").orEmpty().toSet()
                        receiveConflicts.get()?.takeIf { it.job === running && it.id == id }?.let { choice ->
                            require(overwrite.all(choice.allowed::contains))
                            choice.future.complete(overwrite)
                        }
                    }
                    "reset" -> reset()
                    else -> {
                        result.notImplemented()
                        return@setMethodCallHandler
                    }
                }
                result.success(null)
            } catch (error: Exception) {
                result.error(when (error) {
                    is IllegalArgumentException, is org.json.JSONException -> "invalid_ticket"
                    is IOException -> error.message?.takeIf { it in visibleErrors } ?: "operation_failed"
                    else -> "operation_failed"
                }, null, null)
            }
        }
    }

    private fun pick(
        request: Int,
        result: MethodChannel.Result? = null,
        receipt: ReceiptFile? = null,
        ancestor: Int? = null,
        receiveChoice: ReceiveChoice? = null,
    ) {
        check(pendingPicker == null)
        val folder = request != ALBUM && request != DOWNLOAD_FILES
        val initialLocation = if (Build.VERSION.SDK_INT >= 29 && request == SEND_FOLDER) {
            activity.getSystemService(StorageManager::class.java)?.primaryStorageVolume?.createOpenDocumentTreeIntent()
        } else null
        val intent = (initialLocation ?: Intent())
            .setAction(if (folder) Intent.ACTION_OPEN_DOCUMENT_TREE else Intent.ACTION_OPEN_DOCUMENT)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        if (Build.VERSION.SDK_INT >= 26 && request == SEND_FOLDER) {
            readableSendFolder()?.let { current ->
                val initial = if (ancestor == null) DownloadDocuments.document(current)
                    else primarySendAncestor(current, ancestor)
                intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, initial)
            }
        }
        if (Build.VERSION.SDK_INT >= 26 && request == RECEIVE_FOLDER) {
            selectedReceiveFolder?.let { intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, DownloadDocuments.document(it.uri)) }
        }
        if (!folder) {
            intent.setType("*/*").addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true)
            if (request == ALBUM) intent.putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/*", "video/*"))
            if (request == DOWNLOAD_FILES && Build.VERSION.SDK_INT >= 26) {
                intent.putExtra(DocumentsContract.EXTRA_INITIAL_URI, DocumentsContract.buildDocumentUri(
                    "com.android.externalstorage.documents", "primary:Download"))
            }
        }
        if (request == RECEIVE_FOLDER || receipt?.write == true) intent.addFlags(Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        if (request == SEND_FOLDER || request == RECEIVE_FOLDER || request == RECEIPT_FOLDER) {
            intent.addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
        }
        val picker = Picker(request, result, receipt, receiveChoice)
        if (request == ALBUM && Build.VERSION.SDK_INT >= 33) {
            try {
                launchPicker(Intent(MediaStore.ACTION_PICK_IMAGES).putExtra(
                    MediaStore.EXTRA_PICK_IMAGES_MAX, MediaStore.getPickImagesMaxLimit()), picker)
                return
            } catch (_: ActivityNotFoundException) {
                // Some devices only provide the document picker.
            }
        }
        launchPicker(intent, picker)
    }

    private fun launchPicker(intent: Intent, picker: Picker) {
        @Suppress("DEPRECATION")
        activity.startActivityForResult(intent, picker.request)
        pendingPicker = picker
    }

    fun activityResult(request: Int, result: Int, data: Intent?): Boolean {
        if (request == WIFI_SETTINGS) {
            val resume = pendingWifiSettings
            pendingWifiSettings = null
            if (current["status"] in setOf("wifi_disabled", "sender_wifi_disabled")) resume?.invoke()
            return true
        }
        if (request !in pickerRequests) return false
        val picker = pendingPicker?.takeIf { it.request == request } ?: return true
        pendingPicker = null
        if (request == RECEIVE_FOLDER) {
            val choice = picker.receiveChoice
            if (choice != null && activeDestination() === choice) {
                val uri = data?.data?.takeIf { result == Activity.RESULT_OK }
                if (uri == null) publishReceiveFolder()
                else selectReceiveFolder(choice, uri, data.flags)
            }
            return true
        }
        if (result != Activity.RESULT_OK || data == null) {
            picker.result?.success(null)
            return true
        }
        val uris = buildSet {
            data.data?.let(::add)
            data.clipData?.let { clip ->
                repeat(clip.itemCount) { clip.getItemAt(it).uri?.let(::add) }
            }
        }.filter { it.scheme == "content" }
        when {
            uris.isEmpty() -> picker.result?.success(null)
            request == DOWNLOAD_FILES -> picker.result?.success(uris.map(Uri::toString))
            request == ALBUM -> collectSources { uris.map { QuickTransferStorage.Selection(it) } }
            request == SEND_FOLDER -> {
                val folder = uris.first()
                retainReadGrant(folder, data.flags)
                sendFolder = folder
                sendFolderVisit++
                query(requireNotNull(picker.result), "read_failed") { sendFolderDetails(folder) }
            }
            request == RECEIPT_FOLDER -> {
                val folder = uris.first()
                val receipt = requireNotNull(picker.receipt)
                query(requireNotNull(picker.result), "transfer_folder_mismatch") {
                    history.mediaLocation(receipt.id, receipt.path)
                    storage.findTreeFile(folder, receipt.path)
                    retainReadGrant(folder, data.flags, write = receipt.write)
                    if (receipt.write) writableArchiveParent(folder, receipt.path.dropLast(1))
                    history.attachTree(receipt.id, DownloadDocuments.document(folder))
                    true
                }
            }
        }
        return true
    }

    private fun readableSendFolder(): Uri? = sendFolder?.takeIf(::canRead)

    private fun inSendTree(root: Uri, uri: Uri): Boolean =
        uri.scheme == "content" && DocumentsContract.isTreeUri(uri) &&
            uri.authority == root.authority &&
            DocumentsContract.getTreeDocumentId(uri) == DocumentsContract.getTreeDocumentId(root)

    private fun restoreSendFolder(root: Uri): Map<String, Any> {
        val details = sendFolderDetails(root)
        if (preferences.getString(lastSendFolder, null) != root.toString()) return details
        val savedPath = preferences.getString(lastSendPath, null) ?: return details
        val path = runCatching { JSONArray(savedPath) }.getOrNull() ?: return details
        val subfolders = buildList {
            for (index in 0 until path.length()) {
                val folder = Uri.parse(path.optString(index))
                if (!inSendTree(root, folder)) break
                add(runCatching { sendFolderDetails(folder) }.getOrNull() ?: break)
            }
        }
        return details + ("subfolders" to subfolders)
    }

    private fun primarySendPath(folder: Uri): List<String>? {
        if (folder.authority != "com.android.externalstorage.documents") return null
        val id = DocumentsContract.getDocumentId(DownloadDocuments.document(folder))
        if (!id.startsWith("primary:")) return null
        return id.substringAfter(':').split('/').filter(String::isNotEmpty)
    }

    private fun primarySendAncestor(folder: Uri, ancestor: Int): Uri {
        val path = requireNotNull(primarySendPath(folder))
        require(ancestor in path.indices)
        val authority = requireNotNull(folder.authority)
        return if (ancestor == 0) DocumentsContract.buildRootUri(authority, "primary")
        else DocumentsContract.buildDocumentUri(authority, "primary:" + path.take(ancestor).joinToString("/"))
    }

    private fun sendFolderDetails(folder: Uri): Map<String, Any> {
        val document = DownloadDocuments.document(folder)
        val name = activity.contentResolver.query(document,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME, DocumentsContract.Document.COLUMN_MIME_TYPE),
            null, null, null)?.use { cursor ->
            if (cursor.moveToFirst() && cursor.getString(1) == DocumentsContract.Document.MIME_TYPE_DIR) {
                cursor.getString(0)
            } else null
        } ?: throw IOException("read_failed")
        val path = primarySendPath(folder)
        return buildMap {
            put("uri", document.toString())
            put("name", if (path == null) name else path.lastOrNull().orEmpty())
            put("folder", true)
            if (!path.isNullOrEmpty()) put("parentNames", path.dropLast(1))
        }
    }

    private fun retainReadGrant(uri: Uri, flags: Int, write: Boolean = false) {
        if ((flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION) == 0) return
        val wanted = if (write) receiveFolderGrants else Intent.FLAG_GRANT_READ_URI_PERMISSION
        val granted = flags and wanted
        if (granted != 0) runCatching { activity.contentResolver.takePersistableUriPermission(uri, granted) }
    }

    private fun activeDestination(): ReceiveChoice? = destination.get()?.takeIf {
        it.job === running && !it.job.closed && !it.future.isDone && current["status"] == "confirm"
    }

    private fun inspectReceiveFolder(uri: Uri, persistedOnly: Boolean = false): ReceiveTarget.Folder? = runCatching {
        val resolver = activity.contentResolver
        val document = DownloadDocuments.document(uri)
        if (!DownloadDocuments.isGranted(resolver, uri, write = true) &&
            (persistedOnly || activity.checkUriPermission(uri, Process.myPid(), Process.myUid(), receiveFolderGrants) !=
                PackageManager.PERMISSION_GRANTED)) return@runCatching null
        if (!DownloadDocuments.canCreateChildren(resolver, document)) return@runCatching null
        ReceiveTarget.Folder(uri, DownloadDocuments.label(activity, uri))
    }.getOrNull()

    private fun rememberedReceiveFolder(): ReceiveTarget.Folder? {
        val uri = preferences.getString(lastReceiveFolder, null)?.let(Uri::parse)
            ?: runCatching { history.latestFolder() }.getOrNull()
        return uri?.let { inspectReceiveFolder(it, persistedOnly = true) }
    }

    private fun publishReceiveFolder(
        busy: Boolean = false, unavailable: Boolean = false, pickerUnavailable: Boolean = false,
    ) {
        publish("confirm", current + mapOf(
            "receiveFolder" to selectedReceiveFolder?.label,
            "receiveFolderBusy" to busy,
            "receiveFolderUnavailable" to unavailable,
            "receivePickerUnavailable" to pickerUnavailable,
        ))
    }

    private fun chooseReceiveFolder(choice: ReceiveChoice) {
        if (current["receiveFolderBusy"] == true || pendingPicker != null ||
            activeDestination() !== choice || activity.isFinishing || activity.isDestroyed) return
        publishReceiveFolder(busy = true)
        try {
            pick(RECEIVE_FOLDER, receiveChoice = choice)
        } catch (error: Exception) {
            Log.w("LightlyTransfer", "Could not open the receive folder picker: ${error.javaClass.simpleName}")
            publishReceiveFolder(pickerUnavailable = true)
        }
    }

    private fun selectReceiveFolder(choice: ReceiveChoice, uri: Uri, flags: Int) {
        workers.execute {
            if (flags and Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION != 0) {
                val granted = flags and receiveFolderGrants
                if (granted != 0) runCatching { activity.contentResolver.takePersistableUriPermission(uri, granted) }
            }
            val folder = inspectReceiveFolder(uri)
            main.post {
                if (activeDestination() !== choice) return@post
                if (folder != null) selectedReceiveFolder = folder
                publishReceiveFolder(unavailable = folder == null)
            }
        }
    }

    private fun acceptReceiveFolder(selected: List<Int>) {
        val choice = activeDestination() ?: return
        val folder = selectedReceiveFolder ?: return
        if (current["receiveFolderBusy"] == true) return
        val indices = QuickTransferProtocol.selectionWithParents(choice.entries, selected)
        publishReceiveFolder(busy = true)
        workers.execute {
            val available = inspectReceiveFolder(folder.uri)
            main.post {
                if (activeDestination() !== choice) return@post
                if (available != null) {
                    choice.future.complete(ReceiveRequest(available, indices))
                } else {
                    selectedReceiveFolder = null
                    publishReceiveFolder(unavailable = true)
                }
            }
        }
    }

    private fun canRead(uri: Uri): Boolean =
        activity.checkUriPermission(uri, Process.myPid(), Process.myUid(), Intent.FLAG_GRANT_READ_URI_PERMISSION) ==
            PackageManager.PERMISSION_GRANTED ||
            DownloadDocuments.isGranted(activity.contentResolver, uri, write = false)

    private class ReceiptFolderRequired : IOException()

    private fun mediaSource(call: MethodCall): Pair<Uri, String> {
        call.argument<String>("entryUri")?.let { value ->
            val uri = Uri.parse(value)
            require(uri in downloadPreviews || readableSendFolder()?.let { inSendTree(it, uri) } == true)
            return uri to requireNotNull(call.argument<String>("name"))
        }
        val path = requireNotNull(call.argument<List<String>>("path"))
        val receiptId = call.argument<Number>("receiptId")?.toLong()
        if (receiptId == null) {
            val source = sources.firstOrNull { !it.entry.directory && it.entry.path == path }
            call.argument<String>("mediaKey")?.let { require(it == source?.uri?.toString()) }
            return requireNotNull(source).uri to path.last()
        }
        val saved = history.mediaLocation(receiptId, path)
        val label = File(saved.location)
        val uri = when {
            saved.media != null -> saved.media
            saved.tree != null -> {
                if (!canRead(saved.tree)) throw ReceiptFolderRequired()
                storage.findTreeFile(saved.tree, path)
            }
            label.isAbsolute -> {
                val root = label.canonicalFile
                val parent = requireNotNull(defaultFolder()).canonicalFile
                val file = path.fold(root) { directory, name -> File(directory, name) }.canonicalFile
                require(root.path.startsWith(parent.path + File.separator) &&
                    file.path.startsWith(root.path + File.separator) && file.isFile)
                FileProvider.getUriForFile(activity, "${activity.packageName}.download_files", file)
            }
            else -> throw ReceiptFolderRequired()
        }
        return uri to path.last()
    }

    private fun openMedia(call: MethodCall, result: MethodChannel.Result) {
        val jobs = if (call.method == "readTransferThumbnail" && call.argument<Boolean>("large") != true) {
            mediaWorkers
        } else workers
        jobs.execute {
            try {
                if (call.method == "extractTransferZip") {
                    result.success(extractReceiptZip(call))
                    return@execute
                }
                val (uri, name) = mediaSource(call)
                if (call.method == "previewTransferText") {
                    val input = requireNotNull(activity.contentResolver.openInputStream(uri)).buffered()
                    result.success(input.use(QuickTransferDocuments::preview))
                } else if (call.method == "installTransferApk") {
                    require(name.endsWith(".apk", ignoreCase = true))
                    main.post {
                        runCatching {
                            check(!activity.isFinishing && !activity.isDestroyed)
                            activity.startActivity(Intent(Intent.ACTION_VIEW).apply {
                                setDataAndType(uri, "application/vnd.android.package-archive")
                                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            })
                        }.onSuccess { result.success(null) }
                            .onFailure { result.error("file_unavailable", null, null) }
                    }
                } else if (call.method == "playTransferVideo") {
                    val playlist = buildList {
                        add(uri to name)
                        val entries = call.argument<List<Map<String, Any?>>>("playlist").orEmpty()
                        for (entry in entries.take(QuickTransferProtocol.maxEntries - 1)) {
                            runCatching { mediaSource(MethodCall(call.method, entry)) }
                                .getOrNull()?.let(::add)
                        }
                    }.distinctBy { it.first }
                    main.post {
                        if (activity.isFinishing || activity.isDestroyed) {
                            result.error("file_unavailable", null, null)
                        } else {
                            runCatching { playVideo(uri, name, playlist) }
                                .onSuccess { result.success(null) }
                                .onFailure { result.error("file_unavailable", null, null) }
                        }
                    }
                } else if (call.method == "readTransferThumbnail") {
                    val side = if (call.argument<Boolean>("large") == true) 1280 else 384
                    if (call.argument<Boolean>("video") == true) {
                        result.success(videoThumbnail(uri, side))
                    } else {
                        result.success(mapOf("bytes" to imageThumbnail(uri, side, 83)))
                    }
                } else {
                    val bitmap = decodeLocalImage(activity.contentResolver, uri, 2048, checkMime = false)
                    result.success(encodeBitmap(bitmap, 92))
                }
            } catch (_: ReceiptFolderRequired) {
                result.error("transfer_folder_required", null, null)
            } catch (error: IOException) {
                val code = error.message?.takeIf { it in archiveErrors }
                result.error(code ?: "file_unavailable", null, null)
            } catch (_: Exception) {
                result.error("file_unavailable", null, null)
            }
        }
    }

    private fun writableArchiveParent(tree: Uri, path: List<String>): Uri {
        val resolver = activity.contentResolver
        if (!DownloadDocuments.isGranted(resolver, tree, write = true) &&
            activity.checkUriPermission(tree, Process.myPid(), Process.myUid(), receiveFolderGrants) !=
                PackageManager.PERMISSION_GRANTED) throw ReceiptFolderRequired()
        val parent = storage.findTreeEntry(tree, path, folder = true)
        if (!DownloadDocuments.canCreateChildren(resolver, parent)) throw ReceiptFolderRequired()
        return parent
    }

    private fun extractReceiptZip(call: MethodCall): String = synchronized(archiveExtractionLock) {
        val id = requireNotNull(call.argument<Number>("receiptId")).toLong()
        val path = requireNotNull(call.argument<List<String>>("path"))
        val archive = history.mediaLocation(id, path)
        require(path.last().endsWith(".zip", ignoreCase = true))
        val tree = archive.tree ?: throw ReceiptFolderRequired()
        val parentPath = path.dropLast(1)
        val parent = writableArchiveParent(tree, parentPath)
        val resolver = activity.contentResolver
        val names = (DownloadDocuments.entries(resolver, parent) + history.contents(id, parentPath))
            .mapTo(hashSetOf()) { it.getValue("name") as String }
        val stem = path.last().dropLast(4).trim().takeUnless { it.isBlank() || it == "." || it == ".." } ?: "ZIP"
        var directory = stem
        var number = 2
        while (directory in names) {
            val suffix = " (${number++})"
            directory = stem.take(255 - suffix.length) + suffix
        }
        val source = storage.findTreeFile(tree, path)
        val destination = storage.folderDestination(parent, archive.location)
        var complete = false
        try {
            val input = requireNotNull(resolver.openInputStream(source))
            val extracted = input.buffered().use {
                QuickTransferDocuments.extractZip(it, destination, directory, parentPath.size)
            }
            history.addExtracted(id, extracted.map { it.copy(path = parentPath + it.path) })
            complete = true
            directory
        } finally {
            if (!complete && !runCatching { destination.discard() }.getOrDefault(false)) {
                throw IOException("cleanup_failed")
            }
        }
    }

    private fun imageThumbnail(
        uri: Uri, side: Int, quality: Int, format: Bitmap.CompressFormat? = null,
    ): ByteArray {
        val resolver = activity.contentResolver
        val thumbnail = if (Build.VERSION.SDK_INT >= 29) runCatching {
            resolver.loadThumbnail(uri, Size(side, side), null)
        }.getOrNull() else null
        val bitmap = thumbnail ?: decodeLocalImage(resolver, uri, side, checkMime = false)
        return encodeBitmap(bitmap, quality, format)
    }

    private fun encodeBitmap(
        bitmap: Bitmap, quality: Int, format: Bitmap.CompressFormat? = null,
    ): ByteArray = try {
        ByteArrayOutputStream().use { output ->
            val encoding = format ?: if (bitmap.hasAlpha()) Bitmap.CompressFormat.PNG else Bitmap.CompressFormat.JPEG
            check(bitmap.compress(encoding, quality, output))
            output.toByteArray()
        }
    } finally {
        bitmap.recycle()
    }

    private fun videoThumbnail(uri: Uri, side: Int, format: Bitmap.CompressFormat? = null): Map<String, Any?> {
        val media = MediaMetadataRetriever()
        try {
            media.setDataSource(activity, uri)
            val duration = media.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)?.toLongOrNull()
            val frame = if (Build.VERSION.SDK_INT >= 27) {
                media.getScaledFrameAtTime(-1, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, side, side)
            } else {
                media.frameAtTime?.let { bitmap ->
                    val scale = side.toFloat() / maxOf(bitmap.width, bitmap.height)
                    if (scale >= 1f) bitmap else Bitmap.createScaledBitmap(
                        bitmap, (bitmap.width * scale).toInt().coerceAtLeast(1),
                        (bitmap.height * scale).toInt().coerceAtLeast(1), true,
                    ).also { if (it !== bitmap) bitmap.recycle() }
                }
            }
            return mapOf("bytes" to frame?.let { encodeBitmap(it, 85, format) }, "durationMs" to duration)
        } finally {
            media.release()
        }
    }

    private fun downloadSelection(entry: Map<String, Any?>): QuickTransferStorage.Selection {
        (entry["uri"] as? String)?.let { source ->
            val uri = Uri.parse(source)
            require(uri.scheme == "content")
            return QuickTransferStorage.Selection(uri, folder = false)
        }
        val root = File(requireNotNull(entry["path"] as? String)).canonicalFile
        val children = linkedMapOf<File, MutableSet<File>>()
        val paths = entry["files"] as? List<*>
        if (paths == null) {
            require(root.isFile)
        } else {
            require(root.isDirectory && paths.size in 1..QuickTransferProtocol.maxEntries)
            for (path in paths) {
                var child = File(requireNotNull(path as? String)).canonicalFile
                require(child.isFile && child.path.startsWith(root.path + File.separator))
                var depth = 0
                while (child != root) {
                    require(++depth < QuickTransferProtocol.maxDepth)
                    val parent = requireNotNull(child.parentFile)
                    children.getOrPut(parent) { linkedSetOf() }.add(child)
                    child = parent
                }
            }
        }
        fun node(file: File): QuickTransferStorage.Selection {
            val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.download_files", file)
            val entries = children[file]?.map(::node)
            return QuickTransferStorage.Selection(uri, folder = entries != null, children = entries)
        }
        return node(root)
    }

    private fun collectSources(replace: Boolean = false, selections: () -> List<QuickTransferStorage.Selection>) {
        if (replace) sources = emptyList()
        val previous = sources
        readingSources?.close()
        val job = QuickTransferRun()
        readingSources = job
        publishDraft(if (replace) mapOf("status" to "reading") else sendDraft + ("status" to "reading"))
        workers.execute {
            val result = try {
                runCatching { storage.listSources(selections(), previous, job::checkActive) }
            } finally {
                job.close()
            }
            main.post {
                if (readingSources !== job) return@post
                readingSources = null
                result.onSuccess { sources = it }
                publishSelection(error = result.exceptionOrNull()?.let { transferErrorCode(it, "read_failed") })
            }
        }
    }

    private fun publishDraft(draft: Map<String, Any?>) {
        sendDraft = draft
        sink?.success(mapOf("sendDraft" to draft))
    }

    private fun publishSelection(error: String? = null) {
        val entries = sources.map { it.entry }
        publishDraft(summary(entries) + mapOf(
            "status" to if (error != null) "error" else if (entries.isEmpty()) "idle" else "selected",
            "error" to error,
            "contents" to sources.map { source ->
                val entry = source.entry
                mapOf("path" to entry.path, "folder" to entry.directory, "bytes" to entry.size, "mime" to entry.mime,
                    "mediaKey" to source.uri.toString())
            },
        ))
    }

    private fun query(result: MethodChannel.Result, errorCode: String, action: () -> Any) {
        workers.execute {
            try {
                result.success(action())
            } catch (error: Exception) {
                Log.w("LightlyTransfer", "$errorCode: ${error.javaClass.simpleName}")
                result.error(errorCode, null, null)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun withWifiPermission(
        denied: () -> Unit = {
            publish("error", mapOf("error" to "wifi_permission", "hasSelection" to sources.isNotEmpty()))
        },
        action: () -> Unit,
    ) {
        if (network.hasPermission()) action()
        else if (pendingPermission == null) {
            pendingPermission = action to denied
            activity.requestPermissions(network.permissions(), WIFI_PERMISSION)
        }
    }

    fun permissionResult(request: Int) {
        if (request == WRITE_ALBUM_PERMISSION) {
            val (choice, selection, result) = pendingAlbumPermission ?: return
            pendingAlbumPermission = null
            if (choice.job !== running || choice.future.isDone) result.success(null)
            else if (canWriteAlbum()) {
                choice.future.complete(selection)
                result.success(null)
            } else result.error("album_permission", null, null)
            return
        }
        if (request != WIFI_PERMISSION) return
        val (action, denied) = pendingPermission ?: return
        pendingPermission = null
        if (network.hasPermission()) action()
        else denied()
    }

    private fun canWriteAlbum(): Boolean = Build.VERSION.SDK_INT >= 29 ||
        activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED

    @Suppress("DEPRECATION")
    private fun chooseAlbum(selected: List<Int>, result: MethodChannel.Result) {
        val choice = activeDestination()
        if (choice == null || current["receiveFolderBusy"] == true) {
            result.error("album_unavailable", null, null)
            return
        }
        val indices = QuickTransferProtocol.selectionWithParents(choice.entries, selected)
        if (!storage.canSaveToAlbum(indices.map(choice.entries::get))) {
            result.error("album_unavailable", null, null)
            return
        }
        val selection = ReceiveRequest(ReceiveTarget.Album, indices)
        if (canWriteAlbum()) {
            choice.future.complete(selection)
            result.success(null)
        } else {
            check(pendingAlbumPermission == null)
            activity.requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), WRITE_ALBUM_PERMISSION)
            pendingAlbumPermission = PendingAlbum(choice, selection, result)
        }
    }

    fun recoverDirectHotspot() {
        workers.execute { network.recoverDirectHotspot() }
    }

    private fun begin(status: String): QuickTransferRun {
        running?.close()
        val job = QuickTransferRun()
        running = job
        activeShare = null
        pairing.set(null)
        destination.set(null)
        receiveConflicts.set(null)
        selectedReceiveFolder = null
        incomingThumbnails.set(null)
        hotspotSelection.set(null)
        radarHotspots = emptyMap()
        publish(status)
        return job
    }

    private fun transferJob(status: String, sending: Boolean = false): QuickTransferRun {
        val job = begin(status)
        QuickTransferForegroundService.protect(activity.applicationContext, sending)?.let { job.own(it) }
        return job
    }

    private fun work(job: QuickTransferRun, errorCode: String, ticket: Ticket? = null, action: () -> Unit) {
        workers.execute {
            try {
                action()
            } catch (error: Exception) {
                if (!job.closed) {
                    val code = transferErrorCode(error, errorCode)
                    val causes = generateSequence<Throwable>(error) { it.cause }
                        .take(6).joinToString(" → ") { it.javaClass.simpleName }
                    Log.w("LightlyTransfer", "$code: $causes")
                    if (error is ReceiveFailure) {
                        emit(job, "receive_error", mapOf("error" to code, "name" to error.sender))
                    } else if (ticket?.ssid != null && (code == "hotspot_connect_failed" || code == "no_wifi")) {
                        emit(job, "manual_wifi", hotspotDetails(ticket) + ("error" to code))
                    } else {
                        emit(job, "error", mapOf("error" to code, "hasSelection" to sources.isNotEmpty()))
                    }
                }
            } finally {
                job.close()
            }
        }
    }

    private fun transferErrorCode(error: Throwable, fallback: String): String =
        generateSequence(error) { it.cause }.mapNotNull { it.message }
            .firstOrNull { it in visibleErrors } ?: fallback

    private fun publish(status: String, details: Map<String, Any?> = emptyMap()) {
        current = details + ("status" to status)
        sink?.success(current)
        val keepOn = status in setOf("hotspot_connected", "hotspot_sender_choice", "pairing_code",
            "checking_conflicts", "receive_conflicts")
        val flag = WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
        if (keepOn && (activity.window.attributes.flags and flag) == 0) {
            keepsScreenOn = true
            activity.window.addFlags(flag)
        } else if (!keepOn && keepsScreenOn) {
            keepsScreenOn = false
            activity.window.clearFlags(flag)
        }
    }

    private fun emit(job: QuickTransferRun, status: String, details: Map<String, Any?> = emptyMap()) {
        main.post { if (running === job) publish(status, details) }
    }

    private fun startSearch(hotspotError: String? = null) {
        hotspotTicket = null
        pendingWifiSettings = null
        pendingPermission = null
        val job = begin("searching")
        work(job, "search_failed") {
            var previous: Pair<String, Map<String, Any?>>? = null
            var lastLinks = emptyList<QuickTransferNetwork.Link>()
            var offers = emptyList<QuickTransferProtocol.Offer>()
            var hotspotScanStartedAt: Long? = null
            while (!job.closed) {
                val status = if (network.isWifiEnabled()) "results" else "wifi_disabled"
                val links = if (status == "results") network.wifiLinks() else emptyList()
                if (links != lastLinks) {
                    offers = emptyList()
                    lastLinks = links
                }
                val hotspotScan = if (status == "results") hotspotScanStatus() else null
                val hotspots = if (hotspotScan == "active") {
                    val now = SystemClock.elapsedRealtime()
                    val started = hotspotScanStartedAt ?: now.also { hotspotScanStartedAt = it }
                    staleHotspots.entries.removeIf { it.value <= now }
                    network.radarHotspots(allowEarlyRescan = now - started < 20_000)
                        .filterKeys { it !in staleHotspots.keys }
                } else {
                    hotspotScanStartedAt = null
                    emptyMap()
                }
                val hotspotDetails = hotspots.values.sortedBy { it.id }.map {
                    mapOf("id" to it.id, "name" to it.ssid, "kind" to "hotspot")
                }
                val details = mapOf(
                    "offers" to (offerDetails(offers.sortedBy { it.id }) + hotspotDetails),
                    "hotspotError" to hotspotError,
                    "hotspotScan" to hotspotScan,
                )
                val update = status to details
                if (update != previous) main.post {
                    if (running === job && !job.closed) {
                        radarHotspots = hotspots
                        publish(status, details)
                    }
                }
                previous = update
                if (links.isEmpty()) {
                    Thread.sleep(1_200)
                } else {
                    offers = discoverOffers(job, links)
                }
            }
        }
    }

    private fun hotspotScanStatus(): String? = when {
        Build.VERSION.SDK_INT < 29 -> null
        !network.hasScanLocationPermission() -> "permission"
        !network.isScanLocationEnabled() -> "location"
        else -> "active"
    }

    @Suppress("DEPRECATION")
    private fun enableHotspotScan() {
        if (Build.VERSION.SDK_INT < 29 || current["status"] != "results") return
        when (hotspotScanStatus()) {
            "permission" -> activity.requestPermissions(
                arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION),
                HOTSPOT_SCAN_PERMISSION,
            )
            "location" -> activity.startActivity(Intent(Settings.ACTION_LOCATION_SOURCE_SETTINGS))
        }
    }

    private fun joinHotspot(hotspot: QuickTransferNetwork.RadarHotspot) {
        if (!network.isWifiEnabled()) return
        withWifiPermission(denied = { startSearch(hotspotError = "wifi_permission") }) {
            if (radarHotspots[hotspot.id] == hotspot) discoverHotspotSender(hotspot)
        }
    }

    private fun discoverHotspotSender(hotspot: QuickTransferNetwork.RadarHotspot) {
        val job = transferJob("finding_hotspot")
        work(job, "hotspot_connect_failed") {
            val connection = try {
                network.connectDiscoverableHotspot(job, hotspot)
            } catch (_: Exception) {
                if (!job.closed) {
                    main.post { if (running === job) startSearch(hotspotError = "hotspot_connect_failed") }
                }
                return@work
            }
            emit(job, "hotspot_connected", mapOf("ssid" to hotspot.ssid))
            try {
                val offers = discoverOffers(job, connection.links, connection)
                if (connection.lost.isDone) throw IOException("hotspot_connect_failed")
                if (offers.isEmpty()) throw IOException("hotspot_sender_not_found")
                val offer = offers.singleOrNull() ?: chooseHotspotSender(job, connection, offers)
                emit(job, "connecting")
                receiveFrom(job, Ticket(offer), connection.network)
            } catch (error: Exception) {
                if (job.closed) return@work
                if (error is ReceiveFailure) throw error
                val code = if (connection.lost.isDone) "hotspot_connect_failed"
                    else transferErrorCode(error, "connect_failed")
                if (code == "hotspot_sender_not_found") {
                    staleHotspots[hotspot.id] = SystemClock.elapsedRealtime() + 30_000
                }
                emit(job, "hotspot_receive_error", mapOf("error" to code))
            }
        }
    }

    private fun chooseHotspotSender(
        job: QuickTransferRun, connection: QuickTransferNetwork.HotspotConnection, offers: List<QuickTransferProtocol.Offer>,
    ): QuickTransferProtocol.Offer {
        val selection = Choice(job, CompletableFuture<String>())
        val cancel = job.own(Closeable { selection.future.cancel(false) })
        main.post {
            if (running === job && !job.closed && !selection.future.isDone) {
                hotspotSelection.set(selection)
                publish("hotspot_sender_choice", mapOf("offers" to offerDetails(offers.sortedBy { it.id })))
            }
        }
        try {
            val id = try {
                CompletableFuture.anyOf(selection.future, connection.lost).get(90, TimeUnit.SECONDS) as? String
            } catch (error: TimeoutException) {
                throw IOException("offer_expired", error)
            }
            if (id == null) throw IOException("hotspot_connect_failed")
            return offers.firstOrNull { it.id == id } ?: throw IOException("invalid_ticket")
        } finally {
            hotspotSelection.compareAndSet(selection, null)
            job.release(cancel)
        }
    }

    private fun offerDetails(offers: List<QuickTransferProtocol.Offer>): List<Map<String, Any>> = offers.map { offer ->
        buildMap {
            put("id", offer.id)
            put("name", offer.name)
            put("ticket", Ticket(offer).json().toString())
            put("requiresCode", offer.requiresCode)
            offer.deviceType?.let { put("deviceType", it) }
        }
    }

    private fun discoverOffers(
        job: QuickTransferRun,
        links: List<QuickTransferNetwork.Link>,
        hotspot: QuickTransferNetwork.HotspotConnection? = null,
    ): List<QuickTransferProtocol.Offer> {
        val lock = network.acquireDiscoveryLock(job)
        val socket = job.own(DatagramSocket(null))
        try {
            socket.apply {
                reuseAddress = true
                bind(InetSocketAddress(QuickTransferProtocol.port))
                soTimeout = 300
            }
            hotspot?.network?.bindSocket(socket)
            val entries = linkedMapOf<String, QuickTransferProtocol.Offer>()
            val until = SystemClock.elapsedRealtime() + if (hotspot == null) 4_000 else 6_000
            while (!job.closed && hotspot?.lost?.isDone != true && SystemClock.elapsedRealtime() < until && entries.size < 24) {
                val packet = DatagramPacket(ByteArray(1200), 1200)
                try { socket.receive(packet) } catch (_: SocketTimeoutException) { continue }
                val address = packet.address as? Inet4Address ?: continue
                if (hotspot?.owner != null && address != hotspot.owner) continue
                if (links.none { it.address != address && it.contains(address) }) continue
                val offer = runCatching {
                    QuickTransferProtocol.offer(JSONObject(String(packet.data, 0, packet.length, Charsets.UTF_8)), address)
                }.getOrNull() ?: continue
                if (hotspot?.owner == address) return listOf(offer)
                entries[offer.id] = offer
            }
            return entries.values.toList()
        } finally {
            job.release(socket)
            job.release(lock)
        }
    }

    private fun requestSend(forceHotspot: Boolean, systemHotspotOnly: Boolean = false, pairingCode: String? = sendCode) {
        if (readingSources != null) return
        if (sources.isEmpty()) throw IOException("selection_empty")
        sendCode = pairingCode
        val hotspot = forceHotspot || systemHotspotOnly ||
            (network.wifiLinks().isEmpty() && network.publicIpv6Addresses().isEmpty())
        if (hotspot && !systemHotspotOnly && network.needsWifiForFixedHotspot()) {
            begin("sender_wifi_disabled")
        } else if (hotspot && Build.VERSION.SDK_INT >= 26) {
            if (!network.hasPermission()) begin("starting")
            withWifiPermission { startSender(useHotspot = true, systemHotspotOnly = systemHotspotOnly, pairingCode = pairingCode) }
        } else {
            startSender(hotspot, pairingCode = pairingCode)
        }
    }

    private fun startSender(useHotspot: Boolean, systemHotspotOnly: Boolean = false, pairingCode: String?) {
        val job = transferJob("starting", sending = true)
        val selected = sources
        work(job, "send_failed") {
            val hotspot = if (useHotspot) {
                try {
                    network.startHotspot(job, systemHotspotOnly) {
                        val share = activeShare?.takeIf { it.job === job }
                        if (share == null || !share.hasContactedDevices()) {
                            emit(job, "error", mapOf("error" to "hotspot_stopped", "hasSelection" to true))
                        } else {
                            share.finish(interrupted = true)
                        }
                        job.close()
                    }
                } catch (error: Exception) {
                    if (error.message in hotspotStartErrors) throw error
                    throw IOException("hotspot_unavailable", error)
                }
            } else null
            try {
                waitForReceivers(job, selected, hotspot, pairingCode)
            } catch (error: SocketException) {
                if (hotspot?.wifiDirect != true || job.closed) throw error
                Log.w("LightlyTransfer", "Wi-Fi Direct link lost; retrying with the system hotspot")
                job.close()
                main.post {
                    if (running === job) startSender(useHotspot = true, systemHotspotOnly = true, pairingCode = pairingCode)
                }
            }
        }
    }

    private fun deviceName(): String {
        val name = try {
            Settings.Global.getString(activity.contentResolver, Settings.Global.DEVICE_NAME)
        } catch (_: SecurityException) {
            null
        }
        return name.orEmpty().filterNot { it.isISOControl() }.trim().take(60).ifEmpty { "Android" }
    }

    private fun waitForReceivers(
        job: QuickTransferRun,
        selected: List<QuickTransferStorage.Source>,
        hotspot: QuickTransferNetwork.Hotspot?,
        pairingCode: String?,
    ) {
        val link = hotspot?.link ?: network.wifiLinks().firstOrNull()
        val ipv6Addresses = if (hotspot == null) network.publicIpv6Addresses(link?.network) else emptyList()
        if (link == null && ipv6Addresses.isEmpty()) throw IOException("no_wifi")
        val identity = QuickTransferProtocol.serverIdentity()
        val id = QuickTransferProtocol.newId()
        val name = deviceName()
        fun listen(address: InetAddress, key: String? = null): SenderEndpoint {
            val listener = job.own(identity.context.serverSocketFactory.createServerSocket(0, 16, address) as SSLServerSocket)
            listener.soTimeout = 250
            val offer = QuickTransferProtocol.Offer(id, name, address, listener.localPort, identity.fingerprint,
                requiresCode = pairingCode != null, supportsQueue = true, supportsThumbnails = true,
                deviceType = "mobile", supportsSelection = true)
            return SenderEndpoint(listener, Ticket(offer, hotspot?.ssid, hotspot?.password, hotspot?.wpa3 == true, key))
        }
        val ipv4 = link?.let {
            try {
                listen(it.address)
            } catch (error: SocketException) {
                if (ipv6Addresses.isEmpty()) throw error
                null
            }
        }
        val ipv6Key = if (ipv6Addresses.isNotEmpty()) QuickTransferProtocol.newId() else null
        val ipv6 = ipv6Addresses.firstNotNullOfOrNull { address ->
            try {
                listen(address, requireNotNull(ipv6Key))
            } catch (_: SocketException) {
                null
            }
        }
        val endpoints = listOfNotNull(ipv4, ipv6)
        if (endpoints.isEmpty()) throw IOException("ipv6_send_failed")
        val ticket = ipv4?.ticket?.json()?.toString()
        val ipv6Ticket = ipv6?.ticket?.json()?.toString()
        val contents = summary(selected.map { it.entry }) + ("shareId" to id)
        val invitation = contents + mapOf(
            "code" to pairingCode, "hotspot" to (hotspot != null), "qr" to ticket?.let(::qrImage),
            "ticket" to ticket, "ipv6Qr" to ipv6Ticket?.let(::qrImage), "ipv6Ticket" to ipv6Ticket,
            "discoverableHotspot" to (hotspot?.discoverable == true),
            "ssid" to hotspot?.ssid, "password" to hotspot?.password,
        )
        val announcement = if (ipv4 != null) {
            val bytes = ipv4.ticket.offer.announcement().toString().toByteArray(Charsets.UTF_8)
            val datagram = DatagramPacket(bytes, bytes.size, link.broadcast, QuickTransferProtocol.port)
            try {
                val announcer = job.own(DatagramSocket(InetSocketAddress(link.address, 0))).apply { broadcast = true }
                announcer to datagram
            } catch (_: SocketException) {
                null // The connection information remains usable without broadcasts.
            }
        } else null
        val manifest = QuickTransferProtocol.manifest(selected.map { it.entry }).toString()
        val share = QuickTransferSendSession(job) { ended, devices ->
            val details = if (ended) contents else invitation
            emit(job, if (ended) "share_finished" else "sharing", details + ("devices" to devices))
        }
        main.post {
            if (running === job && !job.closed) {
                activeShare = share
                publish("sharing", invitation + ("devices" to emptyList<Map<String, Any?>>()))
            }
        }
        try {
            var lastBroadcast = Long.MIN_VALUE
            while (!job.closed && !share.expired()) {
                if (hotspot?.wifiDirect == true && NetworkInterface.getByInetAddress(hotspot.link.address)?.isUp != true) {
                    throw SocketException("Wi-Fi Direct interface is down")
                }
                val now = SystemClock.elapsedRealtime()
                if (announcement != null && (lastBroadcast == Long.MIN_VALUE || now - lastBroadcast >= 500)) {
                    // The QR can still connect when a Wi-Fi network suppresses broadcasts.
                    val (announcer, datagram) = announcement
                    runCatching { announcer.send(datagram) }
                    lastBroadcast = now
                }
                for (endpoint in endpoints) {
                    val peer = try { endpoint.listener.accept() as SSLSocket } catch (_: SocketTimeoutException) { continue }
                    val allowed = if (endpoint === ipv6) QuickTransferProtocol.isIpv6Address(peer.inetAddress)
                        else link != null && (peer.inetAddress as? Inet4Address)?.let(link::contains) == true
                    if (!allowed || !share.admit()) {
                        peer.close()
                        continue
                    }
                    job.own(peer)
                    workers.execute {
                        try {
                            sendToPeer(share, peer, endpoint.ticket, selected, manifest, pairingCode)
                        } catch (error: Exception) {
                            if (!job.closed) Log.d("LightlyTransfer", "Peer disconnected: " + error.javaClass.simpleName)
                        } finally {
                            job.release(peer)
                            share.disconnect()
                        }
                    }
                }
            }
            if (!job.closed) share.finish()
        } catch (error: SocketException) {
            if (!share.hasContactedDevices()) throw error
            share.finish(interrupted = true)
        }
    }

    private fun sendToPeer(
        share: QuickTransferSendSession, peer: SSLSocket, ticket: Ticket,
        selected: List<QuickTransferStorage.Source>, manifest: String, pairingCode: String?,
    ) {
        val job = share.job
        peer.soTimeout = 8_000
        peer.startHandshake()
        val input = DataInputStream(peer.inputStream.buffered())
        val out = DataOutputStream(peer.outputStream.buffered())
        if (pairingCode != null) peer.soTimeout = 115_000
        val request = verifyPeer(job, input, out, ticket, pairingCode) ?: return
        val name = request.optString("name").trim().take(60).ifEmpty { "Android" }
        val supportsQueue = request.optBoolean("queue")
        val device = share.addDevice(name, peer.inetAddress.hostAddress.orEmpty())
        var outcome = "failed"
        try {
            job.checkActive()
            // The receiver reads the acceptance flag before the manifest.
            out.writeBoolean(true)
            QuickTransferProtocol.writeMessage(out, manifest)
            peer.soTimeout = 120_000
            val files = awaitReceiveAcceptance(job, input, out, selected, request.optBoolean("thumbnails"),
                ticket.offer.supportsSelection && request.optBoolean("selectFiles"))
            if (files == null) {
                outcome = "cancelled"
                return
            }
            val queueHeartbeat: (() -> Unit)? = if (supportsQueue) ({
                out.writeByte(QuickTransferProtocol.queued)
                out.flush()
            }) else null
            share.withSlot(device, queueHeartbeat) {
                job.checkActive()
                if (supportsQueue) {
                    out.writeByte(QuickTransferProtocol.ready)
                    out.flush()
                }
                val details = summary(files.map { it.entry })
                val progress = Progress { stats -> share.update(device, "receiving", details + stats) }
                sendFiles(job, files, out, progress)
                if (input.readBoolean()) {
                    outcome = "completed"
                    share.update(device, outcome)
                }
            }
        } finally {
            if (outcome != "completed") share.update(device, outcome)
        }
    }

    private fun awaitReceiveAcceptance(
        job: QuickTransferRun, input: DataInputStream, out: DataOutputStream,
        selected: List<QuickTransferStorage.Source>, thumbnails: Boolean, selection: Boolean,
    ): List<QuickTransferStorage.Source>? {
        while (true) {
            job.checkActive()
            when (input.readUnsignedByte()) {
                1 -> return selected
                0 -> return null
                QuickTransferProtocol.thumbnailRequest -> {
                    if (!thumbnails) throw IOException("Invalid file preview request")
                    writeOfferThumbnail(out, selected.getOrNull(input.readInt()))
                }
                QuickTransferProtocol.selectionRequest -> {
                    if (!selection) throw IOException("Unexpected file selection")
                    val count = input.readInt()
                    if (count !in 1..selected.size) throw IOException("Invalid file selection size")
                    val indices = QuickTransferProtocol.selectionWithParents(
                        selected.map { it.entry }, List(count) { input.readInt() })
                    return selected.filterIndexed { index, _ -> index in indices }
                }
                else -> throw IOException("Invalid transfer acceptance")
            }
        }
    }

    private fun writeOfferThumbnail(out: DataOutputStream, source: QuickTransferStorage.Source?) {
        val mime = source?.takeUnless { it.entry.directory }?.let { storage.visualMime(it.entry) }
        val preview = if (source == null || mime == null) null else {
            val task = mediaWorkers.submit<Map<String, Any?>> {
                @Suppress("DEPRECATION")
                val format = if (Build.VERSION.SDK_INT >= 30) Bitmap.CompressFormat.WEBP_LOSSY else Bitmap.CompressFormat.WEBP
                if (mime.startsWith("video/")) videoThumbnail(source.uri, 192, format)
                else mapOf("bytes" to imageThumbnail(source.uri, 192, 75, format))
            }
            try { task.get(2, TimeUnit.SECONDS) } catch (_: Exception) {
                task.cancel(true)
                null
            }
        }
        val bytes = (preview?.get("bytes") as? ByteArray)?.takeIf { it.size in 1..QuickTransferProtocol.maxThumbnailBytes }
        out.writeInt(bytes?.size ?: 0)
        if (bytes != null) {
            out.writeLong((preview["durationMs"] as? Number)?.toLong() ?: -1)
            out.write(bytes)
        }
        out.flush()
    }

    private fun sendFiles(
        job: QuickTransferRun, selected: List<QuickTransferStorage.Source>, out: DataOutputStream, progress: Progress,
    ) {
        progress.report(force = true)
        val buffer = ByteArray(QuickTransferProtocol.chunkSize)
        for (item in selected) {
            job.checkActive()
            if (item.entry.directory) continue
            progress.file = item.entry.path.last()
            val hash = MessageDigest.getInstance("SHA-256")
            var bytes = 0L
            storage.open(item).use { file ->
                while (true) {
                    job.checkActive()
                    val count = file.read(buffer)
                    if (count < 0) break
                    if (count == 0) continue
                    bytes += count
                    hash.update(buffer, 0, count)
                    out.writeInt(count)
                    out.write(buffer, 0, count)
                    progress.bytes += count
                    progress.report()
                }
            }
            if (item.entry.size?.let { it != bytes } == true) throw IOException("Source changed")
            out.writeInt(0)
            out.write(hash.digest())
            progress.completed++
            progress.report(force = true)
        }
        out.flush()
    }

    private fun verifyPeer(
        job: QuickTransferRun, input: DataInputStream, out: DataOutputStream,
        ticket: Ticket, pairingCode: String?,
    ): JSONObject? {
        repeat(QuickTransferProtocol.pairingAttempts) {
            job.checkActive()
            val request = JSONObject(QuickTransferProtocol.readMessage(input, 1024))
            if (request.optString("id") != ticket.offer.id) return null
            val requiredKey = ticket.crossSubnetKey
            if (requiredKey != null) {
                val key = request.opt("crossSubnetKey") as? String ?: return null
                if (!MessageDigest.isEqual(requiredKey.toByteArray(Charsets.UTF_8), key.toByteArray(Charsets.UTF_8))) return null
            }
            val verifying = request.optBoolean("verifyCode")
            if (pairingCode == null && !verifying) return request
            if (pairingCode == null || !verifying) {
                // Older receivers interpret the first boolean as the transfer approval.
                out.writeBoolean(false)
                out.flush()
                return null
            }
            val matches = MessageDigest.isEqual(pairingCode.toByteArray(Charsets.UTF_8),
                request.optString("pairingCode").toByteArray(Charsets.UTF_8))
            if (!matches) SystemClock.sleep(650)
            out.writeBoolean(matches)
            out.flush()
            if (matches) return request
        }
        return null
    }

    private fun connectAutomatically(ticket: Ticket) {
        running?.close()
        running = null
        when {
            Build.VERSION.SDK_INT < 29 -> publish("manual_wifi", hotspotDetails(ticket))
            !network.isWifiEnabled() -> publish("wifi_disabled")
            else -> withWifiPermission {
                if (hotspotTicket === ticket) startReceiver(ticket, useHotspot = true)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun openWifiPanel() {
        val ticket = hotspotTicket
        val resume: () -> Unit = when (current["status"]) {
            "wifi_disabled" -> { { if (ticket != null) connectAutomatically(ticket) else startSearch() } }
            "sender_wifi_disabled" -> { { requestSend(forceHotspot = true) } }
            else -> return
        }
        if (network.isWifiEnabled()) {
            resume()
            return
        }
        if (pendingWifiSettings != null) return
        try {
            if (Build.VERSION.SDK_INT >= 29) {
                activity.startActivityForResult(Intent(Settings.Panel.ACTION_WIFI), WIFI_SETTINGS)
            } else {
                activity.startActivityForResult(Intent(Settings.ACTION_WIFI_SETTINGS), WIFI_SETTINGS)
            }
        } catch (_: ActivityNotFoundException) {
            activity.startActivityForResult(Intent(Settings.ACTION_WIFI_SETTINGS), WIFI_SETTINGS)
        }
        pendingWifiSettings = resume
    }

    private fun startReceiver(ticket: Ticket, useHotspot: Boolean) {
        val job = transferJob(if (useHotspot) "joining_hotspot" else "connecting")
        work(job, "connect_failed", ticket) {
            val offer = ticket.offer
            val route = when (val host = offer.host) {
                is Inet6Address -> null // Use the system IPv6 route, including mobile data.
                is Inet4Address -> if (useHotspot) {
                    network.connectHotspot(job, requireNotNull(ticket.ssid), requireNotNull(ticket.password),
                        ticket.wpa3, host)
                } else {
                    network.wifiLinks().firstOrNull { it.contains(host) }?.network ?: throw IOException("no_wifi")
                }
                else -> throw IOException("connect_failed")
            }
            if (useHotspot) emit(job, "connecting")
            receiveFrom(job, ticket, route)
        }
    }

    private fun receiveFrom(job: QuickTransferRun, ticket: Ticket, route: Network?) {
        val offer = ticket.offer
        val socket = job.own(route?.socketFactory?.createSocket() ?: Socket())
        socket.connect(InetSocketAddress(offer.host, offer.port), 7_000)
        val peer = job.own(QuickTransferProtocol.receiverContext(offer.fingerprint).socketFactory
            .createSocket(socket, offer.host.hostAddress, offer.port, true) as SSLSocket)
        peer.soTimeout = 75_000
        peer.startHandshake()
        val input = DataInputStream(peer.inputStream.buffered())
        val out = DataOutputStream(peer.outputStream.buffered())
        val request = JSONObject().put("id", offer.id).put("name", deviceName())
            .put("queue", offer.supportsQueue)
            .put("thumbnails", offer.supportsThumbnails)
            .put("selectFiles", offer.supportsSelection)
        ticket.crossSubnetKey?.let { request.put("crossSubnetKey", it) }
        if (offer.requiresCode) {
            verifySenderCode(job, offer, input, out, request)
            emit(job, "connecting")
        } else {
            QuickTransferProtocol.writeMessage(out, request.toString())
        }
        if (!input.readBoolean()) throw IOException("rejected")
        val entries = QuickTransferProtocol.parseManifest(JSONArray(QuickTransferProtocol.readMessage(input)))
        try {
            receiveFiles(job, peer, ticket, input, out, entries)
        } catch (error: Exception) {
            val code = when (error) {
                is SocketTimeoutException -> "receive_connection_timeout"
                is EOFException, is SocketException, is SSLException -> "receive_connection_lost"
                else -> transferErrorCode(error, "receive_failed")
            }
            throw ReceiveFailure(code, error, offer.name)
        }
    }

    private inline fun <T> receiveStorage(code: String = "receive_write_failed", action: () -> T): T = try {
        action()
    } catch (error: Exception) {
        val found = transferErrorCode(error, code)
        val reason = if (generateSequence<Throwable>(error) { it.cause }.any {
                it is ErrnoException && it.errno == OsConstants.ENOSPC
            }) "not_enough_space" else found
        throw IOException(reason, error)
    }

    private fun verifySenderCode(
        job: QuickTransferRun, offer: QuickTransferProtocol.Offer,
        input: DataInputStream, out: DataOutputStream, request: JSONObject,
    ) {
        request.put("verifyCode", true)
        repeat(QuickTransferProtocol.pairingAttempts) { attempt ->
            val entered = CompletableFuture<String>()
            val choice = Choice(job, entered)
            val cancel = job.own(Closeable { entered.cancel(false) })
            main.post {
                if (running === job && !entered.isDone) {
                    pairing.set(choice)
                    publish("pairing_code", mapOf("name" to offer.name, "invalid" to (attempt > 0)))
                }
            }
            val code = try { entered.get(105, TimeUnit.SECONDS) }
                catch (error: TimeoutException) { throw IOException("offer_expired", error) }
                finally {
                    pairing.compareAndSet(choice, null)
                    job.release(cancel)
                }
            job.checkActive()
            QuickTransferProtocol.writeMessage(out, request.put("pairingCode", code).toString())
            if (input.readBoolean()) return
        }
        throw IOException("pairing_code_attempts")
    }

    private fun receiveFiles(
        job: QuickTransferRun, peer: SSLSocket, ticket: Ticket, input: DataInputStream,
        out: DataOutputStream, entries: List<QuickTransferProtocol.Entry>,
    ) {
        val invitation = summary(entries) + ("name" to ticket.offer.name)
        val chosen = CompletableFuture<ReceiveRequest>()
        val choice = ReceiveChoice(job, entries, chosen)
        val cancel = job.own(Closeable { chosen.cancel(false) })
        val previews = if (ticket.offer.supportsThumbnails) {
            job.own(IncomingThumbnails(job, ticket.offer.id, entries.size))
        } else null
        val rememberedFolder = rememberedReceiveFolder()
        main.post {
            if (running === job && !chosen.isDone) {
                destination.set(choice)
                selectedReceiveFolder = rememberedFolder
                incomingThumbnails.set(previews)
                publish("confirm", invitation + mapOf(
                    "receiveFolder" to rememberedFolder?.label,
                    "incomingId" to previews?.id,
                    "selectFiles" to ticket.offer.supportsSelection,
                    "items" to entries.map { entry ->
                        mapOf("path" to entry.path, "folder" to entry.directory, "bytes" to entry.size,
                            "mime" to entry.mime, "albumSupported" to (!entry.directory && storage.visualMime(entry) != null))
                    }))
            }
        }
        val (locationChoice, requested) = try {
            if (previews == null) chosen.get(110, TimeUnit.SECONDS)
            else awaitDestinationWithThumbnails(peer, input, out, chosen, previews)
        } catch (error: TimeoutException) {
            throw IOException("offer_expired", error)
        } finally {
            destination.compareAndSet(choice, null)
            if (previews != null) {
                incomingThumbnails.compareAndSet(previews, null)
                job.release(previews)
            }
            job.release(cancel)
        }
        job.checkActive()
        val target = when (locationChoice) {
            ReceiveTarget.Album -> storage.albumDestination(requested.map(entries::get))
            is ReceiveTarget.Folder -> storage.folderDestination(locationChoice.uri, locationChoice.label)
        }
        var finished = false
        try {
            val conflicts = if (locationChoice is ReceiveTarget.Folder) {
                emit(job, "checking_conflicts")
                receiveStorage("receive_folder_unreadable") {
                    target.receiveConflicts(entries.withIndex().filter { it.index in requested }, job::checkActive)
                }
            } else emptyList()
            val overwrite = if (conflicts.isEmpty()) emptySet() else {
                awaitReceiveConflicts(job, peer, ticket, input, out, conflicts)
            }
            target.allowOverwrites(conflicts.filter { it.index in overwrite }.mapTo(hashSetOf()) { it.path })
            val skippedPaths = conflicts.filterNot { it.index in overwrite }.mapTo(hashSetOf()) { it.path }
            val indices = QuickTransferProtocol.selectionAfterSkipping(entries, requested, skippedPaths)
            val selected = entries.filterIndexed { index, _ -> index in indices }
            val skipped = requested.count { it !in indices && (!entries[it].directory || entries[it].path in skippedPaths) }
            val details = summary(selected) + mapOf("name" to ticket.offer.name, "skipped" to skipped)
            job.checkActive()
            if (indices.isEmpty()) {
                runCatching { out.writeBoolean(false); out.flush() }
                finished = true
                emit(job, "received", details + ("allSkipped" to true))
                return
            }
            val actualEntries = ArrayList<QuickTransferProtocol.Entry>(selected.size)
            val partialTransfer = ticket.offer.supportsSelection && selected.size != entries.size
            if (partialTransfer) {
                out.writeByte(QuickTransferProtocol.selectionRequest)
                out.writeInt(indices.size)
                for (index in indices.sorted()) out.writeInt(index)
            } else {
                out.writeBoolean(true)
            }
            out.flush()
            if (ticket.offer.supportsQueue) awaitTransferSlot(job, peer, input, details)
            peer.soTimeout = 45_000
            val progress = Progress { stats -> emit(job, "receiving", details + stats) }
            progress.report(force = true)
            val buffer = ByteArray(QuickTransferProtocol.chunkSize)
            for ((index, entry) in entries.withIndex()) {
                job.checkActive()
                val keep = index in indices
                if (partialTransfer && !keep) continue
                if (entry.directory) {
                    if (keep) {
                        receiveStorage { target.createFolder(entry.path) }
                        actualEntries.add(entry)
                    }
                    continue
                }
                if (keep) progress.file = entry.path.last()
                val hash = if (keep) MessageDigest.getInstance("SHA-256") else null
                var bytes = 0L
                val output = if (keep) receiveStorage { target.createFile(entry) } else null
                output.use { file ->
                    while (true) {
                        job.checkActive()
                        val count = input.readInt()
                        if (count == 0) break
                        if (count !in 1..buffer.size || entry.size?.let { bytes > it - count } == true) {
                            throw IOException("Invalid file length")
                        }
                        input.readFully(buffer, 0, count)
                        bytes += count
                        if (file != null) {
                            receiveStorage { file.write(buffer, 0, count) }
                            hash?.update(buffer, 0, count)
                            progress.bytes += count
                            progress.report()
                        }
                    }
                    val digest = ByteArray(32).also(input::readFully)
                    if ((hash != null && !MessageDigest.isEqual(digest, hash.digest())) ||
                        entry.size?.let { it != bytes } == true) {
                        throw IOException("receive_integrity_failed")
                    }
                    if (file != null) receiveStorage {
                        file.flush()
                        target.verified(entry, digest)
                    }
                }
                if (!keep) continue
                actualEntries.add(entry.copy(size = bytes))
                progress.completed++
                progress.report(force = true)
            }
            job.checkActive()
            receiveStorage { target.publish(job::checkActive) }
            job.checkActive()
            receiveStorage { target.commitOverwrites() }
            finished = true
            runCatching { out.writeBoolean(true); out.flush() }
            val overwritesClean = target.finishOverwrites()
            if (locationChoice is ReceiveTarget.Folder) {
                preferences.edit().putString(lastReceiveFolder, locationChoice.uri.toString()).apply()
            }
            val location = target.location
            val saved = runCatching {
                history.record(ticket.offer.name, location, actualEntries, progress.bytes, target.tree, target.mediaUris)
            }
                .onFailure { Log.w("LightlyTransfer", "Could not save transfer history: ${it.javaClass.simpleName}") }
            emit(job, "received", details + mapOf("folder" to location, "bytes" to progress.bytes,
                "album" to (locationChoice == ReceiveTarget.Album), "historySaved" to saved.isSuccess,
                "receiptId" to saved.getOrNull(), "overwritesClean" to overwritesClean))
        } finally {
            if (!finished && !runCatching { target.discard() }.getOrDefault(false) && !job.closed) {
                throw IOException("cleanup_failed")
            }
        }
    }

    private fun awaitReceiveConflicts(
        job: QuickTransferRun, peer: SSLSocket, ticket: Ticket, input: DataInputStream,
        out: DataOutputStream, conflicts: List<QuickTransferStorage.ReceiveConflict>,
    ): Set<Int> {
        val id = QuickTransferProtocol.newId()
        val response = CompletableFuture<Set<Int>>()
        val allowed = conflicts.filter { it.canOverwrite }.mapTo(hashSetOf()) { it.index }
        val choice = ConflictChoice(job, id, allowed, response)
        val cancel = job.own(Closeable { response.cancel(false) })
        try {
            job.checkActive()
            val details = mapOf("conflictId" to id, "conflicts" to conflicts.map {
                mapOf("index" to it.index, "path" to it.path.joinToString("/"), "canOverwrite" to it.canOverwrite)
            })
            main.post {
                if (running === job && !response.isDone) {
                    receiveConflicts.set(choice)
                    publish("receive_conflicts", details)
                }
            }
            if (!ticket.offer.supportsThumbnails) return response.get(105, TimeUnit.SECONDS)
            val until = SystemClock.elapsedRealtime() + 105_000
            peer.soTimeout = 8_000
            while (!response.isDone) {
                job.checkActive()
                val remaining = until - SystemClock.elapsedRealtime()
                if (remaining <= 0) throw TimeoutException()
                // Peers return an empty preview for an invalid index. This keeps acceptance open.
                readOfferThumbnail(input, out, -1)
                try { return response.get(minOf(remaining, 20_000), TimeUnit.MILLISECONDS) }
                catch (_: TimeoutException) { continue }
            }
            return response.get()
        } catch (error: TimeoutException) {
            throw IOException("offer_expired", error)
        } finally {
            receiveConflicts.compareAndSet(choice, null)
            job.release(cancel)
        }
    }

    private fun awaitDestinationWithThumbnails(
        peer: SSLSocket, input: DataInputStream, out: DataOutputStream,
        chosen: CompletableFuture<ReceiveRequest>, previews: IncomingThumbnails,
    ): ReceiveRequest {
        val started = SystemClock.elapsedRealtime()
        val until = started + 300_000
        var nextKeepAlive = started + receiveReviewKeepAliveMillis
        peer.soTimeout = 8_000
        while (!chosen.isDone) {
            previews.job.checkActive()
            val now = SystemClock.elapsedRealtime()
            val remaining = until - now
            if (remaining <= 0) throw IOException("offer_expired")
            if (now >= nextKeepAlive) {
                // A preview request also keeps older senders with thumbnail support connected.
                readOfferThumbnail(input, out, -1)
                nextKeepAlive = SystemClock.elapsedRealtime() + receiveReviewKeepAliveMillis
                continue
            }
            val request = previews.next(minOf(remaining, nextKeepAlive - now)) ?: continue
            var preview: Map<String, Any?>? = null
            try {
                if (!chosen.isDone) {
                    preview = readOfferThumbnail(input, out, request.index)
                    nextKeepAlive = SystemClock.elapsedRealtime() + receiveReviewKeepAliveMillis
                }
            } finally {
                request.result.success(preview)
            }
        }
        return chosen.get()
    }

    private fun readOfferThumbnail(input: DataInputStream, out: DataOutputStream, index: Int): Map<String, Any?>? {
        out.writeByte(QuickTransferProtocol.thumbnailRequest)
        out.writeInt(index)
        out.flush()
        val size = input.readInt()
        if (size == 0) return null
        if (size !in 1..QuickTransferProtocol.maxThumbnailBytes) throw IOException("Invalid file preview size")
        val duration = input.readLong().takeIf { it >= 0 }
        val bytes = ByteArray(size).also(input::readFully)
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        return runCatching {
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
            if (bounds.outWidth !in 1..512 || bounds.outHeight !in 1..512) null
            else mapOf("bytes" to bytes, "durationMs" to duration)
        }.getOrNull()
    }

    private fun awaitTransferSlot(job: QuickTransferRun, peer: SSLSocket, input: DataInputStream, details: Map<String, Any?>) {
        peer.soTimeout = 15_000
        var queued = false
        while (true) {
            job.checkActive()
            when (input.readUnsignedByte()) {
                QuickTransferProtocol.ready -> return
                QuickTransferProtocol.queued -> if (!queued) {
                    queued = true
                    emit(job, "queued", details)
                }
                else -> throw IOException("Invalid transfer queue message")
            }
        }
    }

    private class Progress(private val publish: (Map<String, Any?>) -> Unit) {
        private var sampleTime = SystemClock.elapsedRealtime()
        private var sampleBytes = 0L
        private var speed = 0L
        private var lastReported = 0L
        var bytes = 0L
        var completed = 0
        var file = ""
        fun report(force: Boolean = false) {
            val now = SystemClock.elapsedRealtime()
            if (!force && now - lastReported < 250) return
            lastReported = now
            val elapsed = now - sampleTime
            if (elapsed >= 1000 || (speed == 0L && elapsed >= 250)) {
                speed = (bytes - sampleBytes) * 1000L / elapsed
                sampleTime = now
                sampleBytes = bytes
            }
            publish(mapOf("transferred" to bytes, "completed" to completed,
                "file" to file, "speed" to speed))
        }
    }

    private fun summary(entries: List<QuickTransferProtocol.Entry>): Map<String, Any?> {
        val files = entries.filterNot { it.directory }
        val bytes = if (files.all { it.size != null }) {
            files.fold(0L) { total, entry -> Math.addExact(total, entry.size!!) }
        } else null
        return mapOf("files" to files.size, "directories" to entries.size - files.size, "bytes" to bytes)
    }

    private fun parseTicket(value: String): Ticket {
        require(value.length <= 2500)
        val data = JSONObject(value)
        val address = data.getString("host")
        val host = if (address.contains(':')) {
            require(address.matches(Regex("[0-9a-fA-F:]{2,39}")))
            InetAddress.getByName(address).also { require(it is Inet6Address) }
        } else {
            val bytes = address.split(".").map { it.toIntOrNull()?.takeIf { n -> n in 0..255 } }
            require(bytes.size == 4 && bytes.none { it == null })
            InetAddress.getByAddress(bytes.map { it!!.toByte() }.toByteArray())
        }
        require(!host.isLoopbackAddress && !host.isAnyLocalAddress && !host.isMulticastAddress)
        val offer = requireNotNull(QuickTransferProtocol.offer(data, host))
        val ssid = data.optString("ssid").takeIf { it.isNotEmpty() }
        val password = data.optString("password").takeIf { it.isNotEmpty() }
        val key = if (data.isNull("crossSubnetKey")) null else data.get("crossSubnetKey")
        require(key == null || (key is String && key.matches(Regex("[a-f0-9]{32}"))))
        if (host is Inet6Address) require(key != null && ssid == null && QuickTransferProtocol.isIpv6Address(host))
        require(ssid == null || (ssid.toByteArray().size <= 32 && (password?.length ?: 0) in 8..63))
        return Ticket(offer, ssid, password, data.optBoolean("wpa3"), key)
    }

    private fun hotspotDetails(ticket: Ticket): Map<String, Any?> =
        mapOf("ssid" to ticket.ssid, "password" to ticket.password, "canRetry" to (Build.VERSION.SDK_INT >= 29))

    private fun qrImage(data: String): ByteArray {
        val size = 420
        val matrix = QRCodeWriter().encode(data, BarcodeFormat.QR_CODE, size, size,
            mapOf(EncodeHintType.CHARACTER_SET to "UTF-8"))
        val pixels = IntArray(size * size) { index ->
            if (matrix[index % size, index / size]) Color.BLACK else Color.WHITE
        }
        val image = Bitmap.createBitmap(pixels, size, size, Bitmap.Config.ARGB_8888)
        return try {
            ByteArrayOutputStream().use { result ->
                image.compress(Bitmap.CompressFormat.PNG, 100, result)
                result.toByteArray()
            }
        } finally { image.recycle() }
    }

    private fun reset() {
        val job = running
        running = null
        activeShare = null
        job?.close()
        pairing.set(null)
        destination.set(null)
        receiveConflicts.set(null)
        selectedReceiveFolder = null
        incomingThumbnails.set(null)
        hotspotSelection.set(null)
        radarHotspots = emptyMap()
        pendingPermission = null
        pendingPicker?.result?.success(null)
        pendingPicker = null
        pendingAlbumPermission?.result?.success(null)
        pendingAlbumPermission = null
        sendCode = null
        hotspotTicket = null
        pendingWifiSettings = null
        readingSources?.close()
        readingSources = null
        sources = emptyList()
        publish("idle")
        publishDraft(mapOf("status" to "idle"))
    }

    override fun close() {
        sink = null
        reset()
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        workers.shutdownNow()
        mediaWorkers.shutdownNow()
    }

    private companion object {
        private const val lastSendFolder = "last_send_folder"
        private const val lastSendPath = "last_send_path"
        private const val lastReceiveFolder = "last_receive_folder"
        private const val receiveReviewKeepAliveMillis = 25_000L
        private const val receiveFolderGrants = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        const val RECEIPT_FOLDER = 4191
        const val SEND_FOLDER = 4192
        const val RECEIVE_FOLDER = 4193
        const val WIFI_PERMISSION = 4194
        const val WIFI_SETTINGS = 4195
        const val ALBUM = 4196
        const val WRITE_ALBUM_PERMISSION = 4197
        const val HOTSPOT_SCAN_PERMISSION = 4199
        const val DOWNLOAD_FILES = 4198
        val pickerRequests = setOf(ALBUM, DOWNLOAD_FILES, RECEIPT_FOLDER, SEND_FOLDER, RECEIVE_FOLDER)
        val archiveErrors = setOf("archive_invalid", "archive_limit", "destination_conflict", "cleanup_failed")
        val hotspotStartErrors = setOf("hotspot_unsupported", "hotspot_unavailable", "hotspot_busy", "hotspot_no_channel",
            "hotspot_disallowed", "hotspot_permission", "hotspot_stopped", "hotspot_start_timeout", "hotspot_address_unavailable")
        val visibleErrors = hotspotStartErrors + setOf("no_wifi", "ipv6_send_failed",
            "hotspot_connect_failed", "hotspot_sender_not_found", "invalid_ticket", "offer_expired", "rejected",
            "not_enough_space", "receive_failed", "cleanup_failed", "destination_conflict", "invalid_receive_selection",
            "receive_connection_timeout", "receive_connection_lost", "receive_folder_unreadable", "receive_write_failed",
            "receive_integrity_failed",
            "invalid_pairing_code", "pairing_code_attempts")
    }
}
