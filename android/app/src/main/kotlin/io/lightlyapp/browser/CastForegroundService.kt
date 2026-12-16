package io.lightlyapp.browser

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.content.ContextCompat

internal class CastForegroundService : Service() {
    companion object {
        private var startedAt = 0L
        private val powerEvents = ArrayDeque<String>()

        fun diagnostics(context: Context): List<String> =
            powerEvents.toList() + powerState(context, context.getString(R.string.reading_diagnostics))

        private fun powerState(context: Context, event: String): String {
            val power = context.getSystemService(PowerManager::class.java)
            val connectivity = context.getSystemService(ConnectivityManager::class.java)
            val network = connectivity.activeNetwork?.let(connectivity::getNetworkCapabilities)
            val route = when {
                network == null -> context.getString(R.string.none)
                network.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> "Wi-Fi"
                else -> context.getString(R.string.other)
            }
            val seconds = (SystemClock.elapsedRealtime() - startedAt) / 1000
            return context.getString(R.string.cast_power_event, seconds, event, power.isInteractive, power.isDeviceIdleMode, !power.isIgnoringBatteryOptimizations(context.packageName), route)
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private val screenEvents = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                Intent.ACTION_SCREEN_OFF -> recordPower(context.getString(R.string.screen_off))
                Intent.ACTION_SCREEN_ON -> recordPower(context.getString(R.string.screen_on))
                PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED -> recordPower(context.getString(R.string.idle_state_changed))
            }
        }
    }

    override fun onCreate() {
        super.onCreate()
        ContextCompat.registerReceiver(this, screenEvents, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
        }, ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    private fun recordPower(event: String) {
        if (powerEvents.size >= 8) powerEvents.removeFirst()
        val state = powerState(this, event)
        powerEvents.addLast(state)
        if ((applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
            Log.d("CastPower", "$state wakeLockHeld=${wakeLock?.isHeld == true}")
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val manager = getSystemService(NotificationManager::class.java)
        val channel = "video_cast"
        if (Build.VERSION.SDK_INT >= 26) {
            manager.createNotificationChannel(
                NotificationChannel(channel, getString(R.string.video_casting), NotificationManager.IMPORTANCE_LOW),
            )
        }
        val openApp = appIntent(4111, Intent.ACTION_MAIN)
        val stopCast = appIntent(4112, MainActivity.STOP_CAST)
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, channel)
            else @Suppress("DEPRECATION") Notification.Builder(this)
        startForeground(4111, builder
            .setSmallIcon(R.drawable.player_cast)
            .setContentTitle(getString(R.string.casting_app_title))
            .setContentText(intent?.getStringExtra("title")?.takeIf { it.isNotBlank() } ?: getString(R.string.the_video_is_playing_on_your))
            .setContentIntent(openApp)
            .addAction(Notification.Action.Builder(null, getString(R.string.stop_casting), stopCast).build())
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .build())
        if (wakeLock == null) {
            wakeLock = getSystemService(PowerManager::class.java)
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "lightly:cast")
                .apply {
                    setReferenceCounted(false)
                    acquire()
                }
        }
        startedAt = SystemClock.elapsedRealtime()
        powerEvents.clear()
        recordPower(getString(R.string.casting_service_started))
        return START_NOT_STICKY
    }

    private fun appIntent(request: Int, action: String): PendingIntent =
        PendingIntent.getActivity(this, request, Intent(this, MainActivity::class.java)
            .setAction(action)
            .addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE)

    override fun onDestroy() {
        unregisterReceiver(screenEvents)
        wakeLock?.takeIf { it.isHeld }?.release()
        wakeLock = null
        recordPower(getString(R.string.casting_service_stopped))
        super.onDestroy()
    }
}
