package dev.chengliu.chengliu

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.nekohasekai.libbox.CommandClient
import io.nekohasekai.libbox.CommandClientHandler
import io.nekohasekai.libbox.CommandClientOptions
import io.nekohasekai.libbox.CommandServer
import io.nekohasekai.libbox.CommandServerHandler
import io.nekohasekai.libbox.ConnectionEvents
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.LogIterator
import io.nekohasekai.libbox.OutboundGroupIterator
import io.nekohasekai.libbox.OutboundGroupItemIterator
import io.nekohasekai.libbox.OverrideOptions
import io.nekohasekai.libbox.SetupOptions
import io.nekohasekai.libbox.StatusMessage
import io.nekohasekai.libbox.StringIterator
import io.nekohasekai.libbox.SystemProxyStatus
import java.io.File
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * Foreground Android service that owns the complete libbox/TUN lifecycle.
 *
 * All blocking libbox operations execute on a dedicated single-thread executor
 * so the Android main thread never stalls or triggers ANRs, while
 * startForeground() runs synchronously in onStartCommand() to satisfy Android's
 * foreground service startup contract.
 */
class ChengliuVpnService : VpnService(), CommandServerHandler {
    private val lock = Any()
    private var commandServer: CommandServer? = null
    private var commandClient: CommandClient? = null
    private var platform: AndroidLibboxPlatform? = null
    private var stopping = false
    private var lastNotificationUpdateMs = 0L

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                executor.execute {
                    stopTunnelInternal(stopSelfAfter = true, userMessage = "已断开")
                }
            }
            ACTION_START -> {
                val configPath = intent.getStringExtra(EXTRA_CONFIG_PATH)
                val profileName = intent.getStringExtra(EXTRA_PROFILE_NAME).orEmpty()
                val initialNode = intent.getStringExtra(EXTRA_ACTIVE_NODE).orEmpty()
                // Satisfy Android's foreground service deadline immediately on the main thread.
                startForeground(
                    NOTIFICATION_ID,
                    buildNotification(
                        title = "澄流 · 正在连接",
                        content = if (profileName.isNotBlank()) "正在启动「$profileName」" else "正在校验代理配置",
                        showDisconnect = true,
                    ),
                )
                executor.execute {
                    startTunnelInternal(configPath, profileName, initialNode)
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onRevoke() {
        appendLog("warn", "Android 系统撤销了 VPN 权限，正在停止代理服务")
        executor.execute {
            stopTunnelInternal(stopSelfAfter = true, userMessage = "VPN 权限已被系统撤销")
        }
        super.onRevoke()
    }

    override fun onDestroy() {
        executor.execute {
            stopTunnelInternal(stopSelfAfter = false, userMessage = "已断开")
        }
        super.onDestroy()
    }

    private fun startTunnelInternal(configPath: String?, profileName: String, initialNode: String) {
        synchronized(lock) {
            if (currentState == STATE_RUNNING || currentState == STATE_STARTING) return
            currentState = STATE_STARTING
            currentMessage = "正在校验代理配置"
            currentProfileName = profileName
            if (initialNode.isNotBlank()) {
                currentActiveNode = initialNode
            }
            lastDownloadBps = 0L
            lastUploadBps = 0L
            trafficAvailable = false
            stopping = false
        }
        emitStateEvent()

        val configFile = configPath?.let(::File)
        val content = try {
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
            ensureLibboxSetup(this)
            val text = configFile.readText(Charsets.UTF_8)
            Libbox.checkConfig(text)
            check(Libbox.hasTunInbound(text)) {
                "Android TUN 模式需要配置包含 tun 入站"
            }
            text
        } catch (error: Throwable) {
            val message = error.message?.takeIf { it.isNotBlank() } ?: "代理配置校验失败"
            appendLog("error", "配置校验失败：$message")
            failStart(STATE_CONFIG_INVALID, message)
            return
        }

        val runtime = AndroidLibboxPlatform(this)
        try {
            updateNotification(
                title = "澄流 · 正在连接",
                content = if (profileName.isNotBlank()) "正在建立隧道 · $profileName" else "正在建立 TUN 隧道",
                showDisconnect = true,
            )
            val server = Libbox.newCommandServer(this, runtime)
            synchronized(lock) {
                platform = runtime
                commandServer = server
            }
            server.start()
            val options = OverrideOptions()
            server.startOrReloadService(content, options)
            synchronized(lock) {
                currentState = STATE_RUNNING
                currentMessage = "代理服务运行中"
                startedAtMs = System.currentTimeMillis()
                activeInstance = this
            }
            appendLog("info", "Android TUN 代理隧道已启动（libbox v${runtimeVersion()}）")
            startTelemetryClient()
            updateNotification(
                title = "澄流 · 已连接",
                content = connectedNotificationText(),
                showDisconnect = true,
            )
            emitStateEvent()
        } catch (error: Throwable) {
            val message = error.message?.takeIf { it.isNotBlank() } ?: "Android VPN 服务启动失败"
            appendLog("error", "VPN 启动失败：$message")
            failStart(STATE_START_FAILED, message)
        }
    }

    private fun startTelemetryClient() {
        val options = CommandClientOptions().apply {
            statusInterval = 1_000_000_000L // 1 second
            addCommand(Libbox.CommandStatus)
            addCommand(Libbox.CommandLog)
            addCommand(Libbox.CommandGroup)
        }
        val handler = object : CommandClientHandler {
            override fun connected() = Unit

            override fun disconnected(message: String?) {
                // Only treat unexpected disconnects as informational when we are already stopping.
                if (!stopping && currentState == STATE_RUNNING && !message.isNullOrBlank()) {
                    appendLog("warn", "libbox 控制通道断开：$message")
                }
            }

            override fun setDefaultLogLevel(level: Int) = Unit

            override fun clearLogs() {
                synchronized(logLock) {
                    logBuffer.clear()
                }
                emitEvent(mapOf("kind" to "logs_cleared"))
            }

            override fun writeLogs(messageList: LogIterator?) {
                if (messageList == null) return
                val entries = ArrayList<Map<String, Any>>()
                val now = System.currentTimeMillis()
                while (messageList.hasNext()) {
                    val item = messageList.next() ?: continue
                    val clean = stripAnsi(item.message ?: "").trim()
                    if (clean.isEmpty()) continue
                    val level = mapLogLevel(item.level)
                    val entry = appendLogEntry(level, clean, now)
                    entries.add(entry)
                }
                if (entries.isNotEmpty()) {
                    emitEvent(mapOf("kind" to "log", "entries" to entries))
                }
            }

            override fun writeStatus(message: StatusMessage?) {
                if (message == null || currentState != STATE_RUNNING) return
                val down = message.downlink.coerceAtLeast(0L)
                val up = message.uplink.coerceAtLeast(0L)
                val available = message.trafficAvailable
                lastDownloadBps = down
                lastUploadBps = up
                trafficAvailable = available
                emitEvent(
                    mapOf(
                        "kind" to "traffic",
                        "downloadBps" to down,
                        "uploadBps" to up,
                        "downlinkTotal" to message.downlinkTotal,
                        "uplinkTotal" to message.uplinkTotal,
                        "connectionsIn" to message.connectionsIn,
                        "connectionsOut" to message.connectionsOut,
                        "trafficAvailable" to available,
                        "timestampMs" to System.currentTimeMillis(),
                    ),
                )
                val nowElapsed = SystemClock.elapsedRealtime()
                if (nowElapsed - lastNotificationUpdateMs >= 2000L) {
                    lastNotificationUpdateMs = nowElapsed
                    updateNotification(
                        title = "澄流 · 已连接",
                        content = connectedNotificationText(),
                        showDisconnect = true,
                    )
                }
            }

            override fun writeGroups(message: OutboundGroupIterator?) {
                if (message == null) return
                var selectedGroup: String? = null
                var selectedNode: String? = null
                while (message.hasNext()) {
                    val group = message.next() ?: continue
                    if (group.selectable) {
                        if (selectedGroup == null || group.tag == currentActiveGroup) {
                            selectedGroup = group.tag
                            selectedNode = group.selected
                        }
                    }
                }
                if (!selectedGroup.isNullOrBlank() && !selectedNode.isNullOrBlank()) {
                    val changed = currentActiveGroup != selectedGroup || currentActiveNode != selectedNode
                    currentActiveGroup = selectedGroup
                    currentActiveNode = selectedNode
                    if (changed) {
                        updateNotification(
                            title = "澄流 · 已连接",
                            content = connectedNotificationText(),
                            showDisconnect = true,
                        )
                        emitEvent(
                            mapOf(
                                "kind" to "group",
                                "groupTag" to selectedGroup,
                                "selected" to selectedNode,
                            ),
                        )
                    }
                }
            }

            override fun writeOutbounds(message: OutboundGroupItemIterator?) = Unit

            override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) = Unit

            override fun updateClashMode(newMode: String?) = Unit

            override fun writeConnectionEvents(events: ConnectionEvents?) = Unit
        }
        val client = Libbox.newCommandClient(handler, options)
        synchronized(lock) {
            commandClient = client
        }
        runCatching { client.connect() }.onFailure { error ->
            appendLog("warn", "未能连接 libbox 状态通道：${error.message ?: error}")
        }
    }

    private fun failStart(state: String, message: String) {
        synchronized(lock) {
            currentState = state
            currentMessage = message
        }
        stopTunnelInternal(stopSelfAfter = true, preserveFailureState = true)
    }

    private fun stopTunnelInternal(
        stopSelfAfter: Boolean = false,
        userMessage: String = "已断开",
        preserveFailureState: Boolean = false,
    ) {
        val server: CommandServer?
        val client: CommandClient?
        val runtime: AndroidLibboxPlatform?
        synchronized(lock) {
            if (stopping && !stopSelfAfter) return
            stopping = true
            client = commandClient
            server = commandServer
            runtime = platform
            commandClient = null
            commandServer = null
            platform = null
            if (activeInstance === this) {
                activeInstance = null
            }
        }
        runCatching { client?.disconnect() }
        runCatching { server?.closeService() }
        runCatching { server?.close() }
        runCatching { runtime?.close() }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        } else {
            @Suppress("DEPRECATION")
            runCatching { stopForeground(true) }
        }
        synchronized(lock) {
            val isFailureState = currentState == STATE_CORE_UNAVAILABLE ||
                currentState == STATE_CONFIG_UNAVAILABLE ||
                currentState == STATE_PERMISSION_REQUIRED ||
                currentState == STATE_CONFIG_INVALID ||
                currentState == STATE_START_FAILED
            if (!preserveFailureState || !isFailureState) {
                currentState = STATE_STOPPED
                currentMessage = userMessage
            }
            startedAtMs = 0L
            lastDownloadBps = 0L
            lastUploadBps = 0L
            trafficAvailable = false
            stopping = false
        }
        emitStateEvent()
        if (stopSelfAfter) {
            mainHandler.post { stopSelf() }
        }
    }

    private fun connectedNotificationText(): String {
        val nodePart = when {
            currentActiveNode.isNotBlank() -> currentActiveNode
            currentProfileName.isNotBlank() -> currentProfileName
            else -> "代理服务运行中"
        }
        if (!trafficAvailable) return nodePart
        return "$nodePart  ↓ ${formatRate(lastDownloadBps)}  ↑ ${formatRate(lastUploadBps)}"
    }

    private fun ensureNotificationChannel(): NotificationManager {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    NOTIFICATION_CHANNEL,
                    "澄流 VPN",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "显示澄流 VPN 连接状态与实时速率"
                    setShowBadge(false)
                },
            )
        }
        return manager
    }

    private fun buildNotification(
        title: String,
        content: String,
        showDisconnect: Boolean,
    ): Notification {
        ensureNotificationChannel()
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val pendingFlags = PendingIntent.FLAG_UPDATE_CURRENT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) PendingIntent.FLAG_IMMUTABLE else 0
        val openPending = PendingIntent.getActivity(this, 0, openIntent, pendingFlags)
        val builder = NotificationCompat.Builder(this, NOTIFICATION_CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_vpn)
            .setContentTitle(title)
            .setContentText(content)
            .setContentIntent(openPending)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
        if (showDisconnect) {
            val stopIntent = Intent(this, ChengliuVpnService::class.java).setAction(ACTION_STOP)
            val stopPending = PendingIntent.getService(this, 1, stopIntent, pendingFlags)
            builder.addAction(0, "断开连接", stopPending)
        }
        return builder.build()
    }

    private fun updateNotification(title: String, content: String, showDisconnect: Boolean) {
        val manager = ensureNotificationChannel()
        runCatching {
            manager.notify(NOTIFICATION_ID, buildNotification(title, content, showDisconnect))
        }
    }

    private fun selectOutboundInternal(groupTag: String, outboundTag: String): Map<String, Any> {
        if (currentState != STATE_RUNNING) {
            return mapOf("ok" to false, "message" to "当前未建立代理连接")
        }
        val activeClient = synchronized(lock) { commandClient }
        return try {
            if (activeClient != null) {
                activeClient.selectOutbound(groupTag, outboundTag)
            } else {
                val standalone = Libbox.newStandaloneCommandClient()
                try {
                    standalone.selectOutbound(groupTag, outboundTag)
                } finally {
                    runCatching { standalone.disconnect() }
                }
            }
            currentActiveGroup = groupTag
            currentActiveNode = outboundTag
            updateNotification(
                title = "澄流 · 已连接",
                content = connectedNotificationText(),
                showDisconnect = true,
            )
            emitEvent(
                mapOf(
                    "kind" to "group",
                    "groupTag" to groupTag,
                    "selected" to outboundTag,
                ),
            )
            mapOf("ok" to true, "groupTag" to groupTag, "selected" to outboundTag)
        } catch (error: Throwable) {
            val message = error.message?.takeIf { it.isNotBlank() } ?: "切换节点失败"
            appendLog("warn", "实时切换节点失败：$message")
            mapOf("ok" to false, "message" to message)
        }
    }

    override fun serviceStop() {
        executor.execute {
            stopTunnelInternal(stopSelfAfter = true, userMessage = "代理核心请求停止")
        }
    }

    override fun serviceReload() = Unit

    override fun getSystemProxyStatus(): SystemProxyStatus = SystemProxyStatus().apply {
        available = false
        enabled = false
    }

    override fun setSystemProxyEnabled(enabled: Boolean) = Unit

    override fun triggerNativeCrash() = Unit

    override fun writeDebugMessage(message: String) {
        val clean = stripAnsi(message).trim()
        if (clean.isNotEmpty()) {
            appendLog("info", clean)
        }
    }

    override fun connectSSHAgent(): Int = -1

    companion object {
        const val ACTION_START = "dev.chengliu.chengliu.action.START_VPN"
        const val ACTION_STOP = "dev.chengliu.chengliu.action.STOP_VPN"
        const val EXTRA_CONFIG_PATH = "config_path"
        const val EXTRA_PROFILE_NAME = "profile_name"
        const val EXTRA_ACTIVE_NODE = "active_node"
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
        private const val MAX_LOG_ENTRIES = 500
        private val ANSI_REGEX = Regex("\\u001B\\[[;\\d]*[ -/]*[@-~]")

        private val mainHandler = Handler(Looper.getMainLooper())
        private val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "chengliu-vpn").apply { isDaemon = true }
        }
        private val setupLock = Any()
        private val logLock = Any()
        private val listeners = CopyOnWriteArraySet<(Map<String, Any>) -> Unit>()
        private val logBuffer = ArrayDeque<Map<String, Any>>()

        @Volatile
        private var libboxInitialized = false

        @Volatile
        private var activeInstance: ChengliuVpnService? = null

        @Volatile
        private var logSeq = 0L

        @Volatile
        private var currentState: String = STATE_STOPPED

        @Volatile
        private var currentMessage: String = "已断开"

        @Volatile
        private var currentProfileName: String = ""

        @Volatile
        private var currentActiveGroup: String = ""

        @Volatile
        private var currentActiveNode: String = ""

        @Volatile
        private var startedAtMs: Long = 0L

        @Volatile
        private var lastDownloadBps: Long = 0L

        @Volatile
        private var lastUploadBps: Long = 0L

        @Volatile
        private var trafficAvailable: Boolean = false

        fun addEventListener(listener: (Map<String, Any>) -> Unit) {
            listeners.add(listener)
        }

        fun removeEventListener(listener: (Map<String, Any>) -> Unit) {
            listeners.remove(listener)
        }

        private fun emitEvent(event: Map<String, Any>) {
            if (listeners.isEmpty()) return
            mainHandler.post {
                for (listener in listeners) {
                    runCatching { listener(event) }
                }
            }
        }

        private fun emitStateEvent() {
            emitEvent(
                mapOf(
                    "kind" to "state",
                    "state" to currentState,
                    "message" to currentMessage,
                    "activeGroup" to currentActiveGroup,
                    "activeNode" to currentActiveNode,
                    "startedAtMs" to startedAtMs,
                ),
            )
        }

        private fun appendLog(level: String, message: String) {
            val entry = appendLogEntry(level, message, System.currentTimeMillis())
            emitEvent(mapOf("kind" to "log", "entries" to listOf(entry)))
        }

        private fun appendLogEntry(level: String, message: String, timestampMs: Long): Map<String, Any> {
            synchronized(logLock) {
                logSeq += 1
                val entry = mapOf<String, Any>(
                    "seq" to logSeq,
                    "timestampMs" to timestampMs,
                    "level" to level,
                    "message" to message,
                )
                logBuffer.addFirst(entry)
                while (logBuffer.size > MAX_LOG_ENTRIES) {
                    logBuffer.removeLast()
                }
                return entry
            }
        }

        private fun snapshotLogs(): List<Map<String, Any>> = synchronized(logLock) {
            logBuffer.toList()
        }

        private fun mapLogLevel(level: Int): String = when {
            level <= 2 -> "error"
            level == 3 -> "warn"
            else -> "info"
        }

        private fun stripAnsi(input: String): String = ANSI_REGEX.replace(input, "")

        private fun formatRate(bps: Long): String = when {
            bps >= 1024L * 1024L -> String.format("%.2f MiB/s", bps.toDouble() / (1024.0 * 1024.0))
            bps >= 1024L -> String.format("%.1f KiB/s", bps.toDouble() / 1024.0)
            else -> "$bps B/s"
        }

        private fun ensureLibboxSetup(context: Context) {
            if (libboxInitialized) return
            synchronized(setupLock) {
                if (libboxInitialized) return
                val appContext = context.applicationContext
                val workingDir = File(appContext.filesDir, "singbox").apply { mkdirs() }
                val options = SetupOptions()
                options.basePath = appContext.filesDir.path
                options.workingPath = workingDir.path
                options.tempPath = appContext.cacheDir.path
                options.fixAndroidStack = true
                options.commandServerListenPort = 0
                options.commandServerSecret = ""
                options.logMaxLines = MAX_LOG_ENTRIES.toLong()
                options.appVersion = BuildConfig.VERSION_NAME
                options.appMarketingVersion = BuildConfig.VERSION_NAME
                options.debug = false
                Libbox.setup(options)
                libboxInitialized = true
            }
        }

        private fun runtimeAvailable(): Boolean = runCatching {
            Libbox.touch()
            Libbox.version().isNotBlank()
        }.getOrDefault(false)

        private fun runtimeVersion(): String = runCatching { Libbox.version() }.getOrDefault("")

        private fun hasNotificationPermission(context: Context): Boolean =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.POST_NOTIFICATIONS,
                ) == PackageManager.PERMISSION_GRANTED
            } else {
                true
            }

        fun status(context: Context): Map<String, Any> {
            val available = runtimeAvailable()
            return mapOf(
                "state" to currentState,
                "message" to currentMessage,
                "coreAvailable" to available,
                "runtimeAvailable" to available,
                "runtimeVersion" to runtimeVersion(),
                "vpnPermission" to (VpnService.prepare(context) == null),
                "notificationPermission" to hasNotificationPermission(context),
                "appVersion" to BuildConfig.VERSION_NAME,
                "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
                "activeGroup" to currentActiveGroup,
                "activeNode" to currentActiveNode,
                "startedAtMs" to startedAtMs,
                "downloadBps" to lastDownloadBps,
                "uploadBps" to lastUploadBps,
                "trafficAvailable" to trafficAvailable,
                "logs" to snapshotLogs(),
            )
        }

        fun start(
            context: Context,
            configPath: String?,
            profileName: String? = null,
            activeNode: String? = null,
        ): Map<String, Any> {
            val intent = Intent(context, ChengliuVpnService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_CONFIG_PATH, configPath)
                .putExtra(EXTRA_PROFILE_NAME, profileName.orEmpty())
                .putExtra(EXTRA_ACTIVE_NODE, activeNode.orEmpty())
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            return status(context)
        }

        fun stop(context: Context): Map<String, Any> {
            val instance = activeInstance
            if (instance != null) {
                executor.execute {
                    instance.stopTunnelInternal(stopSelfAfter = true, userMessage = "已断开")
                }
            } else {
                context.stopService(Intent(context, ChengliuVpnService::class.java))
                currentState = STATE_STOPPED
                currentMessage = "已断开"
                startedAtMs = 0L
                lastDownloadBps = 0L
                lastUploadBps = 0L
                trafficAvailable = false
                emitStateEvent()
            }
            return status(context)
        }

        fun selectOutbound(groupTag: String, outboundTag: String): Map<String, Any> {
            val instance = activeInstance
                ?: return mapOf("ok" to false, "message" to "当前未建立代理连接")
            return instance.selectOutboundInternal(groupTag, outboundTag)
        }

        fun clearLogs() {
            synchronized(logLock) {
                logBuffer.clear()
            }
            val instance = activeInstance
            if (instance != null) {
                executor.execute {
                    runCatching { instance.commandClient?.clearLogs() }
                }
            }
            emitEvent(mapOf("kind" to "logs_cleared"))
        }

        fun checkConfig(context: Context, configJson: String): Map<String, Any> {
            if (!runtimeAvailable()) {
                return mapOf("ok" to false, "message" to "Android libbox 核心未加载")
            }
            return try {
                ensureLibboxSetup(context)
                Libbox.checkConfig(configJson)
                mapOf("ok" to true)
            } catch (error: Throwable) {
                mapOf("ok" to false, "message" to (error.message ?: "配置校验失败"))
            }
        }
    }
}
