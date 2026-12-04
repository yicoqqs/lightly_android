package io.lightlyapp.browser

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.IBinder
import android.os.ResultReceiver
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/** Keeps the receive socket active while the system document picker covers the app. */
internal class QuickTransferFolderService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    @Suppress("DEPRECATION")
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val ready = intent?.getParcelableExtra<ResultReceiver>(extraReady)
        val started = runCatching {
            val label = getString(R.string.quick_transfer_select_destination)
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                getSystemService(NotificationManager::class.java).createNotificationChannel(
                    NotificationChannel(channel, getString(R.string.quick_transfer_notification), NotificationManager.IMPORTANCE_LOW),
                )
                Notification.Builder(this, channel)
            } else Notification.Builder(this)
            val notification = builder.setContentTitle(label)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setOnlyAlertOnce(true)
                .setOngoing(true)
                .build()
            ServiceCompat.startForeground(this, notificationId, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        }.onFailure { Log.w("LightlyTransfer", "Could not protect the receive folder picker: ${it.javaClass.simpleName}") }
        if (started.isFailure) stopSelf(startId)
        ready?.send(0, null)
        return START_NOT_STICKY
    }

    companion object {
        private const val channel = "quick_transfer_receive"
        private const val notificationId = 4193
        private const val extraReady = "picker_ready"
        fun start(context: Context, main: Handler, onStarted: () -> Unit) {
            val ready = object : ResultReceiver(main) {
                override fun onReceiveResult(resultCode: Int, resultData: Bundle?) = onStarted()
            }
            ContextCompat.startForegroundService(
                context,
                Intent(context, QuickTransferFolderService::class.java).putExtra(extraReady, ready),
            )
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, QuickTransferFolderService::class.java))
        }
    }
}
