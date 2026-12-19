package io.lightlyapp.browser

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.net.wifi.WifiManager
import android.os.PowerManager
import android.os.IBinder
import java.io.Closeable
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

internal class QuickTransferForegroundService : Service() {
    private var cpu: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val sending = intent?.getBooleanExtra("sending", false) == true
        val started = runCatching {
            val label = getString(if (sending) R.string.quick_transfer_send_active else R.string.quick_transfer_receive_active)
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(channel, getString(R.string.quick_transfer_notification), NotificationManager.IMPORTANCE_LOW),
                )
                Notification.Builder(this, channel)
            } else Notification.Builder(this)
            val notification = builder.setContentTitle(label)
                .setSmallIcon(if (sending) android.R.drawable.stat_sys_upload else android.R.drawable.stat_sys_download)
                .setContentIntent(android.app.PendingIntent.getActivity(this, 4193,
                    Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                    android.app.PendingIntent.FLAG_IMMUTABLE))
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .build()
            ServiceCompat.startForeground(this, notificationId, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        }.onFailure { Log.w("LightlyTransfer", "Foreground transfer unavailable", it) }
        if (started.isFailure) {
            stopSelf(startId)
            return START_NOT_STICKY
        }
        // The owning run closes on completion, cancellation, timeout or failure.
        if (cpu == null) runCatching {
            cpu = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "lightly:transfer").apply { acquire() }
        }.onFailure { Log.w("LightlyTransfer", "CPU lock unavailable", it) }
        if (wifi == null) runCatching {
            val manager = applicationContext.getSystemService(WifiManager::class.java)
            wifi = manager.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "lightly:transfer")
                .apply { acquire() }
        }.onFailure { Log.w("LightlyTransfer", "Wi-Fi lock unavailable", it) }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        runCatching { wifi?.release() }
        runCatching { cpu?.release() }
        super.onDestroy()
    }

    companion object {
        private const val channel = "quick_transfer_receive"
        private const val notificationId = 4193
        private var owner: Any? = null

        // A previous worker can finish closing its sockets after a new run starts.
        @Synchronized
        fun protect(context: Context, sending: Boolean): Closeable? {
            val intent = Intent(context, QuickTransferForegroundService::class.java)
                .putExtra("sending", sending)
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (error: RuntimeException) {
                Log.w("LightlyTransfer", "Cannot start foreground transfer", error)
                return null
            }
            val token = Any()
            owner = token
            return Closeable { release(context, intent, token) }
        }

        @Synchronized
        private fun release(context: Context, intent: Intent, token: Any) {
            if (owner !== token) return
            owner = null
            context.stopService(intent)
        }
    }
}
