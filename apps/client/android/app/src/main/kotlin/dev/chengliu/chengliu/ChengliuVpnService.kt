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
import io.nekohasekai.libbox.CommandServer
import io.nekohasekai.libbox.CommandServerHandler
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.OverrideOptions
import io.nekohasekai.libbox.SetupOptions
import io.nekohasekai.libbox.SystemProxyStatus
import java.io.File

/**
 * Foreground Android service that owns the complete libbox/TUN lifecycle.
 *
 * The service validates the configuration before calling Builder.establish().
 * If libbox fails after the descriptor is created, both the command server and
 * ParcelFileDescriptor are closed before the service exits. That ordering is
 * the guard against leaving Android with a black-hole VPN.
 */
class ChengliuVpnService : VpnService(), CommandServerHandler {
    private val lock = Any()
    private var commandServer: CommandServer? = null
    private var platform: AndroidLibboxPlatform? = null
    private var stopping = false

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
        synchronized(lock) {
            if (currentState == STATE_RUNNING || currentState == STATE_STARTING) return
            currentState = STATE_STARTING
            currentMessage = "正在校验代理配置"
            stopping = false
        }

        val configFile = configPath?.let(::File)
        val runtime = try {
            if (!runtimeAvailable()) {
                failStart(STATE_CORE_UNAVAILABLE, "Android libbox 核心未随 APK 打包")
                return
            }
            if (configFile == null || !configFile.isFile || configFile.length() == 0L) {
                failStart(STATE_CONFIG_UNAVAILABLE, "未找到可用的代理配置")
                return
            }
            if (prepare(this) != null) {
                failStart(STATE_PERMISSION_REQUIRED, "等待 Android VPN 权限")
                return
            }
            val content = configFile.readText(Charsets.UTF_8)
            Libbox.checkConfig(content)
            check(Libbox.hasTunInbound(content)) {
                "Android TUN 模式需要配置包含 tun 入站"
            }
            setupLibbox()
            AndroidLibboxPlatform(this)
        } catch (error: Throwable) {
            failStart(STATE_CONFIG_INVALID, error.message ?: "代理配置校验失败")
            return
        }

        val content = try {
            configFile.readText(Charsets.UTF_8)
        } catch (error: Throwable) {
            failStart(STATE_CONFIG_INVALID, error.message ?: "读取代理配置失败")
            return
        }

        try {
            startNotification()
            val server = Libbox.newCommandServer(this, runtime)
            synchronized(lock) {
                platform = runtime
                commandServer = server
            }
            // Register the server before starting it so a startup exception
            // still reaches failStart() and closes every native resource.
            server.start()
            val options = OverrideOptions()
            server.startOrReloadService(content, options)
            synchronized(lock) {
                currentState = STATE_RUNNING
                currentMessage = "代理服务运行中"
            }
        } catch (error: Throwable) {
            failStart(STATE_START_FAILED, error.message ?: "Android VPN 服务启动失败")
        }
    }

    private fun setupLibbox() {
        val workingDir = File(filesDir, "singbox").apply { mkdirs() }
        val options = SetupOptions()
        options.basePath = filesDir.path
        options.workingPath = workingDir.path
        options.tempPath = cacheDir.path
        options.fixAndroidStack = true
        options.commandServerListenPort = 0
        options.commandServerSecret = ""
        options.appVersion = BuildConfig.VERSION_NAME
        options.appMarketingVersion = BuildConfig.VERSION_NAME
        options.debug = false
        Libbox.setup(options)
    }

    private fun failStart(state: String, message: String) {
        synchronized(lock) {
            currentState = state
            currentMessage = message
        }
        stopTunnel(stopSelfAfter = true)
    }

    private fun stopTunnel(stopSelfAfter: Boolean = false) {
        val server: CommandServer?
        val runtime: AndroidLibboxPlatform?
        synchronized(lock) {
            if (stopping && !stopSelfAfter) return
            stopping = true
            server = commandServer
            runtime = platform
            commandServer = null
            platform = null
        }
        runCatching { server?.closeService() }
        runCatching { server?.close() }
        runCatching { runtime?.closeTun() }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
        synchronized(lock) {
            if (currentState != STATE_CORE_UNAVAILABLE &&
                currentState != STATE_CONFIG_UNAVAILABLE &&
                currentState != STATE_PERMISSION_REQUIRED &&
                currentState != STATE_CONFIG_INVALID &&
                currentState != STATE_START_FAILED
            ) {
                currentState = STATE_STOPPED
                currentMessage = "已断开"
            }
            stopping = false
        }
        if (stopSelfAfter) stopSelf()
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
            .setContentText("代理服务启动中")
            .setContentIntent(pendingIntent)
            .setOngoing(true)
            .build()
        startForeground(NOTIFICATION_ID, notification)
    }

    override fun serviceStop() {
        stopTunnel()
    }

    override fun serviceReload() {
        // A profile reload is deliberately routed through a fresh start from
        // Flutter until mobile profile storage is connected to Rust.
    }

    override fun getSystemProxyStatus(): SystemProxyStatus = SystemProxyStatus().apply {
        available = false
        enabled = false
    }

    override fun setSystemProxyEnabled(enabled: Boolean) = Unit

    override fun triggerNativeCrash() = Unit

    override fun writeDebugMessage(message: String) = Unit

    override fun connectSSHAgent(): Int = -1

    companion object {
        const val ACTION_START = "dev.chengliu.chengliu.action.START_VPN"
        const val ACTION_STOP = "dev.chengliu.chengliu.action.STOP_VPN"
        const val EXTRA_CONFIG_PATH = "config_path"
        const val STATE_STOPPED = "stopped"
        const val STATE_STARTING = "starting"
        const val STATE_RUNNING = "running"
        const val STATE_CORE_UNAVAILABLE = "core_unavailable"
        const val STATE_CONFIG_UNAVAILABLE = "config_unavailable"
        const val STATE_CONFIG_INVALID = "config_invalid"
        const val STATE_PERMISSION_REQUIRED = "permission_required"
        const val STATE_START_FAILED = "start_failed"

        private const val NOTIFICATION_CHANNEL = "chengliu_vpn"
        private const val NOTIFICATION_ID = 1881

        @Volatile
        private var currentState: String = STATE_STOPPED

        @Volatile
        private var currentMessage: String = "已断开"

        private fun runtimeAvailable(): Boolean = runCatching {
            Libbox.touch()
            Libbox.version().isNotBlank()
        }.getOrDefault(false)

        fun status(context: Context): Map<String, Any> {
            val available = runtimeAvailable()
            return mapOf(
                "state" to currentState,
                "message" to currentMessage,
                "coreAvailable" to available,
                "runtimeAvailable" to available,
                "runtimeVersion" to runCatching { Libbox.version() }.getOrDefault(""),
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
            currentState = STATE_STOPPED
            currentMessage = "已断开"
            return status(context)
        }
    }
}
