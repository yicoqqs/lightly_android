package io.lightlyapp.browser

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.location.LocationManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.MacAddress
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.SoftApConfiguration
import android.net.wifi.WifiManager
import android.net.wifi.WifiNetworkSpecifier
import android.net.wifi.WifiSsid
import android.net.wifi.p2p.WifiP2pConfig
import android.net.wifi.p2p.WifiP2pGroup
import android.net.wifi.p2p.WifiP2pManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.AtomicFile
import android.util.Log
import java.io.Closeable
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.NetworkInterface
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ExecutionException
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference

internal class QuickTransferRun : Closeable {
    private val lock = Any()
    private val resources = mutableListOf<Closeable>()
    @Volatile var closed = false
        private set

    fun checkActive() {
        if (closed || Thread.currentThread().isInterrupted) throw IOException("Transfer stopped")
    }

    fun <T : Closeable> own(resource: T): T = synchronized(lock) {
        if (closed) {
            runCatching { resource.close() }
            throw IOException("Transfer stopped")
        }
        resources.add(resource)
        resource
    }

    fun release(resource: Closeable) {
        synchronized(lock) { resources.remove(resource) }
        runCatching { resource.close() }
    }

    override fun close() {
        val toClose = synchronized(lock) {
            if (closed) return
            closed = true
            resources.toList().also { resources.clear() }
        }
        for (resource in toClose.asReversed()) runCatching { resource.close() }
    }
}

internal class QuickTransferNetwork(private val activity: Activity) {
    private val connectivity = activity.getSystemService(ConnectivityManager::class.java)
    private val wifi = activity.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
    private val main = Handler(Looper.getMainLooper())
    private val localHotspotRequest = Semaphore(1)
    private val directHotspotOwner = AtomicFile(File(activity.noBackupFilesDir, "quick_transfer_wifi_direct"))
    private val radarScanRequests = ArrayDeque<Long>()

    data class Link(val address: Inet4Address, val prefix: Int, val network: Network?) {
        private val mask: Int get() = -1 shl (32 - prefix)
        private val subnet: Int get() = number(address) and mask
        val broadcast: InetAddress get() {
            val value = subnet or mask.inv()
            return InetAddress.getByAddress(ByteArray(4) { index -> (value ushr (24 - index * 8)).toByte() })
        }

        fun contains(peer: Inet4Address) = number(peer) and mask == subnet

        private fun number(ip: Inet4Address): Int = ip.address.fold(0) { total, byte ->
            (total shl 8) or (byte.toInt() and 255)
        }
    }

    data class Hotspot(
        val ssid: String,
        val password: String,
        val wpa3: Boolean,
        val link: Link,
        val wifiDirect: Boolean = false,
    ) {
        val discoverable: Boolean get() = ssid == HOTSPOT_SSID && password == HOTSPOT_PASSWORD && !wpa3
    }
    data class HotspotConnection(
        val network: Network, val links: List<Link>, val lost: CompletableFuture<Unit>, val owner: Inet4Address?,
    )

    data class RadarHotspot(val ssid: String, val bssid: MacAddress) {
        val id: String get() = "hotspot:$bssid"
    }

    fun hasScanLocationPermission() =
        activity.checkSelfPermission(Manifest.permission.ACCESS_FINE_LOCATION) == PackageManager.PERMISSION_GRANTED

    fun isScanLocationEnabled() =
        activity.getSystemService(LocationManager::class.java)?.isLocationEnabled == true

    @Suppress("DEPRECATION")
    fun radarHotspots(allowEarlyRescan: Boolean): Map<String, RadarHotspot> {
        val requestScan = synchronized(radarScanRequests) {
            val now = SystemClock.elapsedRealtime()
            while (radarScanRequests.firstOrNull()?.let { now - it >= 120_000 } == true) {
                radarScanRequests.removeFirst()
            }
            val interval = if (allowEarlyRescan) 10_000 else 35_000
            val recent = radarScanRequests.lastOrNull()?.let { now - it < interval } == true
            if (radarScanRequests.size >= 4 || recent) false
            else {
                radarScanRequests.addLast(now)
                true
            }
        }
        if (requestScan) runCatching { wifi.startScan() }
        return runCatching {
            val connectedBssid = wifi.connectionInfo?.bssid
            val results = wifi.scanResults
            val now = SystemClock.elapsedRealtime()
            results.mapNotNull { result ->
                val ssid = result.SSID.orEmpty()
                if (!radarHotspotName.matches(ssid) || result.BSSID == connectedBssid ||
                    !result.capabilities.orEmpty().contains("PSK") ||
                    now - result.timestamp / 1_000 !in 0L..45_000L) return@mapNotNull null
                val bssid = runCatching { MacAddress.fromString(result.BSSID.orEmpty()) }.getOrNull()
                    ?: return@mapNotNull null
                RadarHotspot(ssid, bssid)
            }.associateBy { it.id }
        }.getOrDefault(emptyMap())
    }

    private fun permission(): String =
        if (Build.VERSION.SDK_INT >= 33) Manifest.permission.NEARBY_WIFI_DEVICES else Manifest.permission.ACCESS_FINE_LOCATION

    fun permissions(): Array<String> = if (Build.VERSION.SDK_INT >= 33) arrayOf(permission())
        else arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)

    fun hasPermission() = activity.checkSelfPermission(permission()) == PackageManager.PERMISSION_GRANTED

    fun isWifiEnabled() = wifi.isWifiEnabled

    fun needsWifiForFixedHotspot() = supportsWifiDirect() && !isWifiEnabled() && !canConfigureLocalHotspot()

    @Suppress("DEPRECATION")
    fun wifiLinks(): List<Link> = connectivity.allNetworks.flatMap { network ->
        if (connectivity.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) {
            connectivity.getLinkProperties(network)?.ipv4Links(network).orEmpty()
        } else emptyList()
    }

    @Suppress("DEPRECATION")
    fun publicIpv6Addresses(preferred: Network? = null): List<Inet6Address> {
        val networks = listOfNotNull(preferred, connectivity.activeNetwork) + connectivity.allNetworks
        return networks.distinct().flatMap { network ->
            connectivity.getLinkProperties(network)?.linkAddresses.orEmpty()
                .mapNotNull { it.address as? Inet6Address }
        }.filter(QuickTransferProtocol::isPublicIpv6Address)
            .map { Inet6Address.getByAddress(null, it.address, -1) }
            .distinct()
    }

    private fun LinkProperties.ipv4Links(network: Network): List<Link> = linkAddresses.mapNotNull { link ->
        (link.address as? Inet4Address)
            ?.takeIf { !it.isLoopbackAddress && !it.isLinkLocalAddress && link.prefixLength in 1..30 }
            ?.let { Link(it, link.prefixLength, network) }
    }

    fun acquireDiscoveryLock(run: QuickTransferRun): Closeable {
        val lock = wifi.createMulticastLock("lightly-transfer")
        lock.acquire()
        return run.own(Closeable { if (lock.isHeld) lock.release() })
    }

    fun startHotspot(run: QuickTransferRun, systemOnly: Boolean, onStopped: () -> Unit): Hotspot {
        if (Build.VERSION.SDK_INT < 26) throw IOException("hotspot_unsupported")
        if (!systemOnly) {
            val config = fixedHotspotConfiguration()
            if (config != null) {
                tryHotspot(run, "configured local hotspot") { startLocalHotspot(it, config, onStopped) }
                    ?.let { return it }
            }
            if (Build.VERSION.SDK_INT >= 29 && isWifiEnabled() && supportsWifiDirect()) {
                tryHotspot(run, "Wi-Fi Direct hotspot") { startDirectHotspot(it, onStopped) }
                    ?.let { return it }
            }
        }
        try {
            return startSystemHotspot(run, onStopped)
        } catch (error: IOException) {
            if (error.message !in retryableHotspotErrors) throw error
            run.checkActive()
            Thread.sleep(1_500)
            return startSystemHotspot(run, onStopped)
        }
    }

    private fun startSystemHotspot(run: QuickTransferRun, onStopped: () -> Unit): Hotspot {
        val attempt = run.own(QuickTransferRun())
        try {
            return startLocalHotspot(attempt, config = null, onLostHotspot = onStopped)
        } catch (error: Exception) {
            run.release(attempt)
            run.checkActive()
            throw error
        }
    }

    private fun tryHotspot(run: QuickTransferRun, label: String, start: (QuickTransferRun) -> Hotspot): Hotspot? {
        val attempt = run.own(QuickTransferRun())
        return try {
            start(attempt)
        } catch (error: Exception) {
            run.release(attempt)
            run.checkActive()
            Log.w("LightlyTransfer", "Could not start $label: ${error.javaClass.simpleName}")
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun startLocalHotspot(run: QuickTransferRun, config: SoftApConfiguration?, onLostHotspot: () -> Unit): Hotspot {
        val before = localLinks().map { it.address }.toSet()
        val started = CompletableFuture<WifiManager.LocalOnlyHotspotReservation>()
        val ready = AtomicBoolean(false)
        val startupFailure = AtomicReference<IOException?>()
        val released = AtomicBoolean(false)
        fun releaseRequest() {
            if (released.compareAndSet(false, true)) localHotspotRequest.release()
        }
        val callback = object : WifiManager.LocalOnlyHotspotCallback() {
            override fun onStarted(reservation: WifiManager.LocalOnlyHotspotReservation) {
                try {
                    run.own(Closeable {
                        try { reservation.close() } finally { releaseRequest() }
                    })
                    started.complete(reservation)
                } catch (error: IOException) {
                    started.completeExceptionally(error)
                }
            }
            override fun onFailed(reason: Int) {
                Log.w("LightlyTransfer", "Local hotspot startup rejected by Android ($reason)")
                val code = when (reason) {
                    WifiManager.LocalOnlyHotspotCallback.ERROR_INCOMPATIBLE_MODE -> "hotspot_busy"
                    WifiManager.LocalOnlyHotspotCallback.ERROR_NO_CHANNEL -> "hotspot_no_channel"
                    WifiManager.LocalOnlyHotspotCallback.ERROR_TETHERING_DISALLOWED -> "hotspot_disallowed"
                    else -> "hotspot_unavailable"
                }
                failHotspot(IOException(code))
            }
            override fun onStopped() {
                failHotspot(IOException("hotspot_stopped"))
            }

            private fun failHotspot(error: IOException) {
                startupFailure.compareAndSet(null, error)
                if (started.completeExceptionally(error) || started.isCancelled) releaseRequest()
                if (ready.get() && !run.closed) onLostHotspot()
            }
        }
        // A pending request remains active until Android replies, even if the transfer was canceled.
        if (!localHotspotRequest.tryAcquire(3, TimeUnit.SECONDS)) throw IOException("hotspot_busy")
        try {
            run.own(Closeable {
                // Some devices never send a callback after a failed startup. A late reservation still gets closed.
                if (started.cancel(false)) main.postDelayed(::releaseRequest, 8_000)
            })
            run.checkActive()
            if (Build.VERSION.SDK_INT >= 36 && config != null) {
                wifi.startLocalOnlyHotspotWithConfiguration(config, activity.mainExecutor, callback)
            } else {
                wifi.startLocalOnlyHotspot(callback, main)
            }
        } catch (error: Exception) {
            releaseRequest()
            throw when (error) {
                is SecurityException -> IOException("hotspot_permission", error)
                is IllegalStateException -> IOException("hotspot_busy", error)
                else -> error
            }
        }
        val reservation = try {
            started.get(15, TimeUnit.SECONDS)
        } catch (error: ExecutionException) {
            throw error.cause as? IOException ?: error
        } catch (error: TimeoutException) {
            throw IOException("hotspot_start_timeout", error)
        }
        val ssid: String
        val password: String
        var wpa3 = false
        if (Build.VERSION.SDK_INT >= 30) {
            val actual = reservation.softApConfiguration
            ssid = requireNotNull(actual.ssid)
            password = requireNotNull(actual.passphrase)
            wpa3 = actual.securityType == SoftApConfiguration.SECURITY_TYPE_WPA3_SAE
        } else {
            val actual = requireNotNull(reservation.wifiConfiguration)
            ssid = requireNotNull(actual.SSID).removeSurrounding("\"")
            password = requireNotNull(actual.preSharedKey).removeSurrounding("\"")
        }
        repeat(20) {
            run.checkActive()
            startupFailure.get()?.let { throw it }
            val currentWifi = wifiLinks().map { it.address }.toSet()
            val link = localLinks().singleOrNull { it.address !in before && it.address !in currentWifi }
            if (link != null) {
                ready.set(true)
                startupFailure.get()?.let { throw it }
                return Hotspot(ssid, password, wpa3, link)
            }
            Thread.sleep(200)
        }
        // Android can grant a reservation on an already running local-only hotspot.
        val currentWifi = wifiLinks().map { it.address }.toSet()
        startupFailure.get()?.let { throw it }
        val reused = localLinks(accessPointsOnly = true).singleOrNull { it.address !in currentWifi }
            ?: throw IOException("hotspot_address_unavailable")
        run.checkActive()
        ready.set(true)
        startupFailure.get()?.let { throw it }
        return Hotspot(ssid, password, wpa3, reused)
    }

    private fun supportsWifiDirect() = Build.VERSION.SDK_INT >= 29 &&
        activity.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_DIRECT)

    private fun canConfigureLocalHotspot() = Build.VERSION.SDK_INT >= 36 &&
        Build.VERSION.SDK_INT_FULL >= Build.VERSION_CODES_FULL.BAKLAVA + 1

    private fun fixedHotspotConfiguration(): SoftApConfiguration? {
        // The 36.1 setters are public but are outside the project's Android 36 compile SDK.
        if (!canConfigureLocalHotspot()) {
            return null
        }
        return try {
            val builder = SoftApConfiguration.Builder()
            val builderClass = SoftApConfiguration.Builder::class.java
            builderClass.getMethod("setWifiSsid", WifiSsid::class.java)
                .invoke(builder, WifiSsid.fromBytes(HOTSPOT_SSID.toByteArray(Charsets.UTF_8)))
            builderClass.getMethod("setPassphrase", String::class.java, Int::class.javaPrimitiveType)
                .invoke(builder, HOTSPOT_PASSWORD, SoftApConfiguration.SECURITY_TYPE_WPA2_PSK)
            builder.build()
        } catch (error: ReflectiveOperationException) {
            Log.w("LightlyTransfer", "Custom hotspot configuration unavailable: ${error.javaClass.simpleName}")
            null
        }
    }

    fun recoverDirectHotspot() {
        if (Build.VERSION.SDK_INT < 29 || !canInspectDirectGroup() || !directHotspotRequest.tryAcquire()) return
        try {
            val owner = readDirectHotspotOwner() ?: run {
                directHotspotRequest.release()
                return
            }
            val manager = activity.getSystemService(WifiP2pManager::class.java) ?: throw IOException("hotspot_unavailable")
            val channel = manager.initialize(activity, main.looper, null) ?: throw IOException("hotspot_unavailable")
            if (owner == DIRECT_HOTSPOT_STARTING) {
                // A create request sent before process death may still be settling in Android.
                main.postDelayed({ stopDirectHotspot(manager, channel, owner) }, 1_250)
            } else {
                stopDirectHotspot(manager, channel, owner)
            }
        } catch (error: Exception) {
            directHotspotRequest.release()
            Log.w("LightlyTransfer", "Could not recover Wi-Fi Direct hotspot: ${error.javaClass.simpleName}")
        }
    }

    @androidx.annotation.RequiresApi(29)
    private fun startDirectHotspot(run: QuickTransferRun, onStopped: () -> Unit): Hotspot {
        val manager = activity.getSystemService(WifiP2pManager::class.java) ?: throw IOException("hotspot_unavailable")
        if (!directHotspotRequest.tryAcquire(5, TimeUnit.SECONDS)) throw IOException("hotspot_busy")
        val ready = AtomicBoolean(false)
        val channel = try {
            manager.initialize(activity, main.looper) { if (ready.get() && !run.closed) onStopped() }
                ?: throw IOException("hotspot_unavailable")
        } catch (error: Exception) {
            directHotspotRequest.release()
            throw error
        }
        val requestLock = Any()
        var owner: String? = null
        val creationAccepted = AtomicBoolean(false)
        run.own(Closeable {
            synchronized(requestLock) {
                val recorded = owner
                if (recorded == null) releaseDirectChannel(channel)
                else stopDirectHotspot(manager, channel, recorded, creationAccepted::get)
            }
        })
        val existingGroup = directGroup(manager, channel)
        if (existingGroup != null && !isTransferGroup(existingGroup)) {
            throw IOException("Another Wi-Fi Direct group is active")
        }
        val started = CompletableFuture<Unit>()
        run.own(Closeable { started.cancel(false) })
        synchronized(requestLock) {
            run.checkActive()
            val initialOwner = existingGroup?.let(::directGroupIdentity) ?: DIRECT_HOTSPOT_STARTING
            writeDirectHotspotOwner(initialOwner)
            owner = initialOwner
            if (existingGroup != null) {
                // Older releases can leave our dedicated group running after a send.
                started.complete(Unit)
            } else {
                val config = WifiP2pConfig.Builder().setNetworkName(HOTSPOT_SSID).setPassphrase(HOTSPOT_PASSWORD).build()
                manager.createGroup(channel, config, object : WifiP2pManager.ActionListener {
                    override fun onSuccess() {
                        creationAccepted.set(true)
                        started.complete(Unit)
                    }
                    override fun onFailure(reason: Int) {
                        started.completeExceptionally(IOException("Wi-Fi Direct refused group creation ($reason)"))
                    }
                })
            }
        }
        started.get(4, TimeUnit.SECONDS)
        repeat(24) {
            run.checkActive()
            val group = directGroup(manager, channel)
            if (group != null && isTransferGroup(group)) {
                val link = group.`interface`?.let(NetworkInterface::getByName)?.let(::localInterfaceLinks)?.firstOrNull()
                if (link != null) {
                    synchronized(requestLock) {
                        run.checkActive()
                        if (owner == DIRECT_HOTSPOT_STARTING) {
                            val identity = directGroupIdentity(group)
                            writeDirectHotspotOwner(identity)
                            owner = identity
                        }
                    }
                    ready.set(true)
                    return Hotspot(HOTSPOT_SSID, HOTSPOT_PASSWORD, wpa3 = false, link = link, wifiDirect = true)
                }
            }
            Thread.sleep(250)
        }
        throw IOException("hotspot_unavailable")
    }

    private fun isTransferGroup(group: WifiP2pGroup) =
        group.isGroupOwner && group.networkName == HOTSPOT_SSID && group.passphrase == HOTSPOT_PASSWORD

    private fun directGroupIdentity(group: WifiP2pGroup): String {
        val networkId = if (Build.VERSION.SDK_INT >= 30) group.networkId else -1
        return "${group.`interface`.orEmpty()}|${group.owner?.deviceAddress.orEmpty()}|$networkId"
    }

    private fun canInspectDirectGroup() =
        supportsWifiDirect() && isWifiEnabled() && hasPermission() &&
            (Build.VERSION.SDK_INT >= 33 || isScanLocationEnabled())

    private fun readDirectHotspotOwner(): String? = try {
        directHotspotOwner.readFully().toString(Charsets.UTF_8)
    } catch (_: FileNotFoundException) {
        null
    }

    private fun writeDirectHotspotOwner(owner: String) {
        val output = directHotspotOwner.startWrite()
        try {
            output.write(owner.toByteArray(Charsets.UTF_8))
        } catch (error: IOException) {
            directHotspotOwner.failWrite(output)
            throw error
        }
        directHotspotOwner.finishWrite(output)
        if (readDirectHotspotOwner() != owner) throw IOException("Could not save Wi-Fi Direct hotspot ownership")
    }

    @androidx.annotation.RequiresApi(29)
    private fun releaseDirectChannel(channel: WifiP2pManager.Channel) {
        try { channel.close() } finally { directHotspotRequest.release() }
    }

    @androidx.annotation.RequiresApi(29)
    private fun stopDirectHotspot(
        manager: WifiP2pManager,
        channel: WifiP2pManager.Channel,
        owner: String,
        creationAccepted: () -> Boolean = { false },
    ) {
        val finished = AtomicBoolean(false)
        val finish = Runnable {
            if (finished.compareAndSet(false, true)) runCatching { releaseDirectChannel(channel) }
        }
        fun queryGroup(cancelPending: Boolean, removing: Boolean = false) {
            if (finished.get()) return
            runCatching {
                manager.requestGroupInfo(channel) { group ->
                    if (finished.get()) return@requestGroupInfo
                    runCatching {
                        val ownGroup = group != null && isTransferGroup(group) &&
                            (owner == DIRECT_HOTSPOT_STARTING || directGroupIdentity(group) == owner)
                        when {
                            removing && ownGroup ->
                                main.postDelayed({ queryGroup(cancelPending = false, removing = true) }, 150)
                            ownGroup ->
                                manager.removeGroup(channel, object : WifiP2pManager.ActionListener {
                                    override fun onSuccess() {
                                        queryGroup(cancelPending = false, removing = true)
                                    }
                                    override fun onFailure(reason: Int) {
                                        Log.w("LightlyTransfer", "Wi-Fi Direct group removal rejected ($reason)")
                                        finish.run()
                                    }
                                })
                            group == null && cancelPending && creationAccepted() ->
                                manager.cancelConnect(channel, object : WifiP2pManager.ActionListener {
                                    override fun onSuccess() { queryGroup(cancelPending = false) }
                                    override fun onFailure(reason: Int) { queryGroup(cancelPending = false) }
                                })
                            else -> {
                                if (canInspectDirectGroup()) directHotspotOwner.delete()
                                finish.run()
                            }
                        }
                    }.onFailure { finish.run() }
                }
            }.onFailure { finish.run() }
        }
        // Keep the channel alive until Android processes the removal request.
        main.postDelayed(finish, 3_000)
        queryGroup(cancelPending = true)
    }

    private fun directGroup(manager: WifiP2pManager, channel: WifiP2pManager.Channel): WifiP2pGroup? {
        val result = CompletableFuture<WifiP2pGroup?>()
        manager.requestGroupInfo(channel) { result.complete(it) }
        return result.get(2, TimeUnit.SECONDS)
    }

    private fun localLinks(accessPointsOnly: Boolean = false): List<Link> {
        val pattern = if (accessPointsOnly) accessPointNames else wifiInterfaceNames
        return NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().flatMap { nic ->
            if (pattern.containsMatchIn(nic.name)) localInterfaceLinks(nic) else emptyList()
        }
    }

    private fun localInterfaceLinks(nic: NetworkInterface): List<Link> {
        if (!nic.isUp || nic.isLoopback) return emptyList()
        return nic.interfaceAddresses.mapNotNull { address ->
            (address.address as? Inet4Address)?.takeIf { it.isSiteLocalAddress && address.networkPrefixLength in 1..30 }
                ?.let { Link(it, address.networkPrefixLength.toInt(), null) }
        }
    }

    fun connectHotspot(run: QuickTransferRun, ssid: String, password: String, wpa3: Boolean, host: Inet4Address): Network =
        requestHotspot(run, ssid, password, wpa3, host).network

    fun connectDiscoverableHotspot(run: QuickTransferRun, hotspot: RadarHotspot): HotspotConnection =
        requestHotspot(run, hotspot.ssid, HOTSPOT_PASSWORD, wpa3 = false, host = null, bssid = hotspot.bssid)

    private fun requestHotspot(
        run: QuickTransferRun,
        ssid: String,
        password: String,
        wpa3: Boolean,
        host: Inet4Address?,
        bssid: MacAddress? = null,
    ): HotspotConnection {
        val specifier = WifiNetworkSpecifier.Builder().setSsid(ssid).apply {
            if (bssid != null) setBssid(bssid)
            if (wpa3) setWpa3Passphrase(password) else setWpa2Passphrase(password)
        }.build()
        val available = CompletableFuture<HotspotConnection>()
        val lost = CompletableFuture<Unit>()
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
                val links = properties.ipv4Links(network)
                if (links.any { host == null || it.contains(host) }) {
                    val owner = (if (Build.VERSION.SDK_INT >= 30) properties.dhcpServerAddress else null)
                        ?: properties.routes.firstNotNullOfOrNull { route ->
                            (route.gateway as? Inet4Address)?.takeIf { route.isDefaultRoute && route.hasGateway() }
                        }
                    available.complete(HotspotConnection(network, links, lost, owner?.takeIf { address ->
                        links.any { it.address != address && it.contains(address) }
                    }))
                }
            }
            override fun onUnavailable() { available.completeExceptionally(IOException("hotspot_connect_failed")) }
            override fun onLost(network: Network) {
                if (!available.completeExceptionally(IOException("hotspot_connect_failed"))) {
                    if (!available.isCompletedExceptionally && available.getNow(null)?.network == network) lost.complete(Unit)
                }
            }
        }
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .setNetworkSpecifier(specifier)
            .build()
        run.own(Closeable {
            available.cancel(false)
            lost.cancel(false)
            runCatching { connectivity.unregisterNetworkCallback(callback) }
        })
        run.checkActive()
        try {
            connectivity.requestNetwork(request, callback, 35_000)
            if (run.closed) runCatching { connectivity.unregisterNetworkCallback(callback) }
            return available.get(36, TimeUnit.SECONDS)
        } catch (error: TimeoutException) {
            throw IOException("hotspot_connect_failed", error)
        }
    }

    private companion object {
        val directHotspotRequest = Semaphore(1)
        const val DIRECT_HOTSPOT_STARTING = "starting"
        val retryableHotspotErrors = setOf("hotspot_busy", "hotspot_unavailable", "hotspot_address_unavailable", "hotspot_stopped")
        val wifiInterfaceNames = Regex("^(wlan|ap|swlan|softap|wigig|wifi)")
        val accessPointNames = Regex("^(ap\\d|softap|wlan\\d+_ap)")
        // Wi-Fi Direct group names must begin with DIRECT- and a two-character identifier.
        const val HOTSPOT_SSID = "DIRECT-QT-Lightly"
        val radarHotspotName = Regex("${Regex.escape(HOTSPOT_SSID)}(?:-[A-Z0-9]{5})?")
        // The app uses a separate, optional pairing code for each transfer.
        const val HOTSPOT_PASSWORD = "Lightly8"
    }
}
