package dev.chengliu.chengliu

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import androidx.core.app.NotificationCompat
import java.io.File

/**
 * Android VPN lifecycle owned by the application.
 *
 * The Windows client starts sing-box through a privileged helper. Android
 * cannot reuse that path. This service is the stable boundary for the future
 * native sing-box runtime and deliberately refuses to create a black-hole VPN
 * while the core/FD bridge is missing.
 */
class ChengliuVpnService : VpnService() {
    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> stopTunnel()
            ACTION_START -> {
                val configPath = intent.getStringExtra(EXTRA_CONFIG_PATH)
                startTunnel(configPath)
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        stopTunnel()
        super.onDestroy()
    }

    private fun startTunnel(configPath: String?) {
        val core = File(applicationInfo.nativeLibraryDir, CORE_FILE_NAME)
        if (!core.exists()) {
            updateState(STATE_CORE_UNAVAILABLE, "未找到 Android sing-box 核心")
            stopSelf()
            return
        }
        if (configPath.isNullOrBlank() || !File(configPath).isFile) {
            updateState(STATE_CONFIG_UNAVAILABLE, "未找到可用的代理配置")
            stopSelf()
            return
        }
        if (VpnService.prepare(this) != null) {
            updateState(STATE_PERMISSION_REQUIRED, "等待 Android VPN 权限")
            stopSelf()
            return
        }

        startNotification()
        // The command-line sing-box binary cannot receive Android's TUN file
        // descriptor safely. Keep the tunnel stopped until the native bridge
        // is installed, so a failed start never black-holes device traffic.
        updateState(STATE_BRIDGE_UNAVAILABLE, "Android TUN 核心桥接尚未接入")
        stopSelf()
    }

    private fun stopTunnel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        updateState(STATE_STOPPED, "已断开")
    }

    private fun startNotification() {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    NOTIFICATION_CHANNEL,
                    "澄流 VPN",
                    NotificationManager.IMPORTANCE_LOW,
                ),
            )
        }
        val intent = Intent(this, MainActivity::class.java)
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        val pendingIntent = PendingIntent.getActivity(this, 0, intent, pendingFlags)
        val notification: Notification = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL)
            .setSmallIcon(android.R.drawable.stat_sys_warning)
            .setContentTitle("澄流")
            .setContentText("代理服务运行中")
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
        startForeground(NOTIFICATION_ID, notification)
    }

    private fun updateState(state: String, message: String) {
        currentState = state
        currentMessage = message
    }

    companion object {
        const val ACTION_START = "dev.chengliu.chengliu.action.START_VPN"
        const val ACTION_STOP = "dev.chengliu.chengliu.action.STOP_VPN"
        const val EXTRA_CONFIG_PATH = "config_path"
        const val STATE_STOPPED = "stopped"
        const val STATE_CORE_UNAVAILABLE = "core_unavailable"
        const val STATE_CONFIG_UNAVAILABLE = "config_unavailable"
        const val STATE_PERMISSION_REQUIRED = "permission_required"
        const val STATE_BRIDGE_UNAVAILABLE = "bridge_unavailable"
        const val CORE_FILE_NAME = "libsingbox.so"

        private const val NOTIFICATION_CHANNEL = "chengliu_vpn"
        private const val NOTIFICATION_ID = 1881

        @Volatile
        private var currentState: String = STATE_STOPPED

        @Volatile
        private var currentMessage: String = "已断开"

        fun status(context: Context): Map<String, Any> {
            val core = File(context.applicationInfo.nativeLibraryDir, CORE_FILE_NAME)
            return mapOf(
                "state" to currentState,
                "message" to currentMessage,
                "coreAvailable" to core.exists(),
                "vpnPermission" to (VpnService.prepare(context) == null),
            )
        }

        fun start(context: Context, configPath: String?): Map<String, Any> {
            val intent = Intent(context, ChengliuVpnService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_CONFIG_PATH, configPath)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            return status(context)
        }

        fun stop(context: Context): Map<String, Any> {
            context.stopService(Intent(context, ChengliuVpnService::class.java))
            return status(context).toMutableMap().apply {
                put("state", STATE_STOPPED)
                put("message", "已断开")
            }
        }
    }
}
