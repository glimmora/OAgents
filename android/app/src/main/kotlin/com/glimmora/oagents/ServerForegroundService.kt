package com.glimmora.oagents

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/**
 * B3: foreground service — menjaga proses proot+opencode tetap hidup saat
 * layar mati / Doze. Hanya memegang PARTIAL wake lock ringan; server
 * sebenarnya adalah proses child RuntimePlugin (service ini TIDAK
 * me-restart-nya; RuntimePlugin watcher yang mengelola siklus proses).
 *
 * Notifikasi menampilkan status terakhir (baris detail) supaya pengguna
 * tahu server masih berjalan di background.
 */
class ServerForegroundService : Service() {

    override fun onCreate() {
        super.onCreate()
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val detail = intent?.getStringExtra(EXTRA_DETAIL) ?: "server opencode berjalan di background"
        val running = intent?.getBooleanExtra(EXTRA_RUNNING, true) ?: true
        if (!running) {
            stopSelf()
            return START_NOT_STICKY
        }
        startInForeground(detail)
        // Wake lock PARTIAL — proot murni userspace; tanpa ini Doze bisa
        // membekukan proses saat layar mati lama.
        val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "oagents:server").apply {
            setReferenceCounted(false)
            acquire(12 * 60 * 60 * 1000L) // maksimum 12 jam, aman baterai
        }
        return START_STICKY
    }

    private fun startInForeground(detail: String) {
        val pi = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val text = "Latar belakang aktif — $detail"
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        builder
            .setContentTitle("OAgents Runtime")
            .setContentText(text)
            .setSmallIcon(0x01080009) // android.R.drawable.stat_sys_download_done
            .setOngoing(true)
            .setContentIntent(pi)
        val notification = builder.build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIF_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    override fun onDestroy() {
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }

    private var wakeLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            val nm = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
            nm.createNotificationChannel(
                NotificationChannel(
                    CHANNEL_ID,
                    "Server opencode berjalan",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "Menandakan server opencode berjalan di background"
                }
            )
        }
    }

    companion object {
        const val CHANNEL_ID = "oagents_server"
        const val NOTIF_ID = 0x0A01
        const val EXTRA_DETAIL = "detail"
        const val EXTRA_RUNNING = "running"

        /** Mulai service foreground; return pesan galat (null = sukses). */
        fun start(context: Context, detail: String): String? {
            return try {
                val intent = Intent(context, ServerForegroundService::class.java)
                    .putExtra(EXTRA_DETAIL, detail)
                    .putExtra(EXTRA_RUNNING, true)
                if (Build.VERSION.SDK_INT >= 26) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                null
            } catch (t: Throwable) {
                // C4/K8: jangan telan — Android 12+ menolak FGS saat app
                // di background (ForegroundServiceStartNotAllowedException);
                // pengguna harus tahu server bisa membeku saat Doze.
                val msg = "foreground service gagal: ${t.javaClass.simpleName} ${t.message ?: ""}"
                android.util.Log.w("OAgents", msg)
                msg
            }
        }

        /** Hentikan service (dipanggil RuntimePlugin saat server berhenti). */
        fun stop(context: Context) {
            try {
                context.stopService(Intent(context, ServerForegroundService::class.java))
            } catch (_: Throwable) {
            }
        }
    }
}
