package dev.chengliu.chengliu

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.nekohasekai.libbox.CommandClient
import io.nekohasekai.libbox.CommandClientHandler
import io.nekohasekai.libbox.CommandClientOptions
import io.nekohasekai.libbox.CommandServer
import io.nekohasekai.libbox.CommandServerHandler
import io.nekohasekai.libbox.Connection
import io.nekohasekai.libbox.ConnectionEvents
import io.nekohasekai.libbox.Connections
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
import java.util.concurrent.atomic.AtomicLong
import org.json.JSONArray
import org.json.JSONObject

internal data class SavedVpnLaunch(
    val configPath: String,
    val profileName: String,
    val activeNode: String,
    val allowBypass: Boolean,
    val excludeSelf: Boolean,
    val wakeLock: Boolean,
    val showNotificationSpeed: Boolean,
    val autoConnectAtBoot: Boolean,
    val allowedAutomationPackages: List<String>,
)

/**
 * Foreground Android service that owns the complete libbox/TUN lifecycle,
 * live status/connections telemetry, wake-lock/screen-state power handling,
 * Quick Settings tile broadcasts, and live Clash mode switching.
 */
class ChengliuVpnService : VpnService(), CommandServerHandler {
    private val lock = Any()
    private val connectionsLock = Any()
    private var commandServer: CommandServer? = null
    private var commandClient: CommandClient? = null
    private var connectionsClient: CommandClient? = null
    private var liveConnections: Connections? = null
    private var platform: AndroidLibboxPlatform? = null
    private var wakeLock: PowerManager.WakeLock? = null
    private var screenReceiverRegistered = false
    private var stopping = false
    private var lastNotificationUpdateMs = 0L
    private var lastConfigPath: String? = null
    private var allowBypassEnabled = false
    private var excludeSelfEnabled = true
    private var wakeLockEnabled = false
    private var showNotificationSpeedEnabled = true

    @Volatile
    private var screenOn = true

    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            val isOn = when (intent?.action) {
                Intent.ACTION_SCREEN_OFF -> false
                Intent.ACTION_SCREEN_ON -> true
                else -> return
            }
            screenOn = isOn
            executor.execute {
                val server = synchronized(lock) { commandServer }
                runCatching { server?.recordScreenState(isOn) }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_STOP -> {
                val expectedGen = launchGeneration.get()
                executor.execute {
                    stopTunnelInternal(
                        stopSelfAfter = true,
                        userMessage = "已断开",
                        expectedGeneration = expectedGen,
                    )
                }
            }
            ACTION_START -> {
                val configPath = intent.getStringExtra(EXTRA_CONFIG_PATH)
                val profileName = intent.getStringExtra(EXTRA_PROFILE_NAME).orEmpty()
                val initialNode = intent.getStringExtra(EXTRA_ACTIVE_NODE).orEmpty()
                val routingMode = intent.getStringExtra(EXTRA_ROUTING_MODE)
                val allowBypass = intent.getBooleanExtra(EXTRA_ALLOW_BYPASS, false)
                val excludeSelf = intent.getBooleanExtra(EXTRA_EXCLUDE_SELF, true)
                val useWakeLock = intent.getBooleanExtra(EXTRA_WAKE_LOCK, false)
                val showSpeed = intent.getBooleanExtra(EXTRA_SHOW_NOTIFICATION_SPEED, true)
                val gen = intent.getLongExtra(EXTRA_LAUNCH_GENERATION, 0L)
                    .takeIf { it > 0L } ?: launchGeneration.incrementAndGet()
                startForeground(
                    NOTIFICATION_ID,
                    buildNotification(
                        title = "澄流 · 正在连接",
                        content = if (profileName.isNotBlank()) "正在启动「$profileName」" else "正在校验代理配置",
                        showDisconnect = true,
                    ),
                )
                executor.execute {
                    startTunnelInternal(
                        configPath = configPath,
                        profileName = profileName,
                        initialNode = initialNode,
                        routingMode = routingMode,
                        allowBypass = allowBypass,
                        excludeSelf = excludeSelf,
                        useWakeLock = useWakeLock,
                        showSpeed = showSpeed,
                        generation = gen,
                    )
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

    private fun startTunnelInternal(
        configPath: String?,
        profileName: String,
        initialNode: String,
        routingMode: String?,
        allowBypass: Boolean,
        excludeSelf: Boolean,
        useWakeLock: Boolean,
        showSpeed: Boolean,
        generation: Long,
    ) {
        if (generation < launchGeneration.get()) return
        val needsRestart = synchronized(lock) {
            currentState == STATE_RUNNING || currentState == STATE_STARTING
        }
        if (needsRestart) {
            stopTunnelInternal(stopSelfAfter = false)
        }
        synchronized(lock) {
            if (generation < launchGeneration.get()) return
            currentState = STATE_STARTING
            currentMessage = "正在校验代理配置"
            currentProfileName = profileName
            if (initialNode.isNotBlank()) {
                currentActiveNode = initialNode
            }
            lastConfigPath = configPath
            allowBypassEnabled = allowBypass
            excludeSelfEnabled = excludeSelf
            wakeLockEnabled = useWakeLock
            showNotificationSpeedEnabled = showSpeed
            lastDownloadBps = 0L
            lastUploadBps = 0L
            lastDownlinkTotal = 0L
            lastUplinkTotal = 0L
            lastConnectionsIn = 0
            lastConnectionsOut = 0
            lastMemoryBytes = 0L
            lastGoroutines = 0
            trafficAvailable = false
            stopping = false
        }
        emitStateEvent()
        broadcastStateChanged(this)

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

        val effectiveExcludeSelf = excludeSelfEnabled && configUsesUserspaceTunStack(content)
        val runtime = AndroidLibboxPlatform(
            service = this,
            allowBypass = allowBypassEnabled,
            excludeSelf = effectiveExcludeSelf,
            onUnderlyingNetworkChanged = {
                executor.execute {
                    val server = synchronized(lock) { commandServer }
                    runCatching { server?.updateWIFIState() }
                }
            },
        )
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
            // libbox restores its cached mode over default_mode. Apply an explicit
            // app selection before publishing RUNNING or subscribing to telemetry.
            // Saved launches (tile/boot) can still resume the last live mode.
            if (routingMode != null) applyClashMode(routingMode)
            if (wakeLockEnabled) {
                acquireWakeLock()
            }
            registerScreenReceiver()
            synchronized(lock) {
                currentState = STATE_RUNNING
                currentMessage = "代理服务运行中"
                startedAtMs = System.currentTimeMillis()
                activeInstance = this
            }
            appendLog("info", "Android TUN 代理隧道已启动（libbox v${runtimeVersion()}）")
            startTelemetryClient()
            if (connectionsWatchingRequested) {
                startConnectionsWatcherInternal()
            }
            updateNotification(
                title = "澄流 · 已连接",
                content = connectedNotificationText(),
                showDisconnect = true,
            )
            emitStateEvent()
            broadcastStateChanged(this)
        } catch (error: Throwable) {
            val message = error.message?.takeIf { it.isNotBlank() } ?: "Android VPN 服务启动失败"
            appendLog("error", "VPN 启动失败：$message")
            failStart(STATE_START_FAILED, message)
        }
    }

    private fun configUsesUserspaceTunStack(configJson: String): Boolean {
        return runCatching {
            val root = JSONObject(configJson)
            val inbounds = root.optJSONArray("inbounds") ?: return@runCatching false
            for (i in 0 until inbounds.length()) {
                val inbound = inbounds.optJSONObject(i) ?: continue
                if (inbound.optString("type").equals("tun", ignoreCase = true)) {
                    return@runCatching inbound.optString("stack").equals("gvisor", ignoreCase = true)
                }
            }
            false
        }.getOrDefault(false)
    }

    private fun startTelemetryClient() {
        val options = CommandClientOptions().apply {
            statusInterval = 1_000_000_000L // 1 second
            addCommand(Libbox.CommandStatus)
            addCommand(Libbox.CommandLog)
            addCommand(Libbox.CommandGroup)
            addCommand(Libbox.CommandClashMode)
        }
        val handler = object : CommandClientHandler {
            override fun connected() = Unit

            override fun disconnected(message: String?) {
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
                if (entries.isNotEmpty() && appInForeground) {
                    emitEvent(mapOf("kind" to "log", "entries" to entries))
                }
            }

            override fun writeStatus(message: StatusMessage?) {
                if (message == null || currentState != STATE_RUNNING) return
                val down = message.downlink.coerceAtLeast(0L)
                val up = message.uplink.coerceAtLeast(0L)
                val downTotal = message.downlinkTotal.coerceAtLeast(0L)
                val upTotal = message.uplinkTotal.coerceAtLeast(0L)
                val connsIn = message.connectionsIn.coerceAtLeast(0)
                val connsOut = message.connectionsOut.coerceAtLeast(0)
                val memory = message.memory.coerceAtLeast(0L)
                val goroutines = message.goroutines.coerceAtLeast(0)
                val available = message.trafficAvailable

                lastDownloadBps = down
                lastUploadBps = up
                lastDownlinkTotal = downTotal
                lastUplinkTotal = upTotal
                lastConnectionsIn = connsIn
                lastConnectionsOut = connsOut
                lastMemoryBytes = memory
                lastGoroutines = goroutines
                trafficAvailable = available

                // Avoid waking the Flutter isolate every second while app is backgrounded.
                if (appInForeground) {
                    emitEvent(
                        mapOf(
                            "kind" to "traffic",
                            "downloadBps" to down,
                            "uploadBps" to up,
                            "downlinkTotal" to downTotal,
                            "uplinkTotal" to upTotal,
                            "connectionsIn" to connsIn,
                            "connectionsOut" to connsOut,
                            "memoryBytes" to memory,
                            "goroutines" to goroutines,
                            "clashMode" to currentClashMode,
                            "trafficAvailable" to available,
                            "timestampMs" to System.currentTimeMillis(),
                        ),
                    )
                }

                if (showNotificationSpeedEnabled && screenOn) {
                    val nowElapsed = SystemClock.elapsedRealtime()
                    val minInterval = if (appInForeground) 2000L else 5000L
                    if (nowElapsed - lastNotificationUpdateMs >= minInterval) {
                        lastNotificationUpdateMs = nowElapsed
                        updateNotification(
                            title = "澄流 · 已连接",
                            content = connectedNotificationText(),
                            showDisconnect = true,
                        )
                    }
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
                        broadcastStateChanged(this@ChengliuVpnService)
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

            override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) {
                val normalized = currentMode?.trim()?.lowercase().orEmpty()
                if (normalized.isNotEmpty()) {
                    currentClashMode = normalized
                    emitEvent(mapOf("kind" to "clash_mode", "mode" to normalized))
                }
            }

            override fun updateClashMode(newMode: String?) {
                val normalized = newMode?.trim()?.lowercase().orEmpty()
                if (normalized.isNotEmpty() && normalized != currentClashMode) {
                    currentClashMode = normalized
                    updateNotification(
                        title = "澄流 · 已连接",
                        content = connectedNotificationText(),
                        showDisconnect = true,
                    )
                    emitEvent(mapOf("kind" to "clash_mode", "mode" to normalized))
                }
            }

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

    private fun startConnectionsWatcherInternal() {
        if (currentState != STATE_RUNNING) return
        synchronized(connectionsLock) {
            if (connectionsClient != null) return
            liveConnections = Libbox.newConnections()
            val options = CommandClientOptions().apply {
                statusInterval = 1_000_000_000L
                addCommand(Libbox.CommandConnections)
            }
            val handler = object : CommandClientHandler {
                override fun connected() = Unit
                override fun disconnected(message: String?) = Unit
                override fun setDefaultLogLevel(level: Int) = Unit
                override fun clearLogs() = Unit
                override fun writeLogs(messageList: LogIterator?) = Unit
                override fun writeStatus(message: StatusMessage?) = Unit
                override fun writeGroups(message: OutboundGroupIterator?) = Unit
                override fun writeOutbounds(message: OutboundGroupItemIterator?) = Unit
                override fun initializeClashMode(modeList: StringIterator?, currentMode: String?) = Unit
                override fun updateClashMode(newMode: String?) = Unit

                override fun writeConnectionEvents(events: ConnectionEvents?) {
                    if (events == null || currentState != STATE_RUNNING) return
                    val snapshot = synchronized(connectionsLock) {
                        val tracker = liveConnections ?: return
                        tracker.applyEvents(events)
                        serializeConnections(tracker)
                    }
                    lastConnectionsSnapshot = snapshot
                    if (appInForeground) {
                        emitEvent(
                            mapOf(
                                "kind" to "connections",
                                "items" to snapshot,
                                "timestampMs" to System.currentTimeMillis(),
                            ),
                        )
                    }
                }
            }
            val client = Libbox.newCommandClient(handler, options)
            connectionsClient = client
            runCatching { client.connect() }.onFailure {
                connectionsClient = null
            }
        }
    }

    private fun stopConnectionsWatcherInternal() {
        val client = synchronized(connectionsLock) {
            val c = connectionsClient
            connectionsClient = null
            liveConnections = null
            c
        }
        runCatching { client?.disconnect() }
    }

    private fun serializeConnections(tracker: Connections): List<Map<String, Any>> {
        tracker.filterState(Libbox.ConnectionStateAll.toInt())
        tracker.sortByDate()
        val iter = tracker.iterator() ?: return emptyList()
        val result = ArrayList<Map<String, Any>>()
        var count = 0
        while (iter.hasNext() && count < MAX_SERIALIZED_CONNECTIONS) {
            val conn = iter.next() ?: continue
            result.add(serializeConnection(conn))
            count++
        }
        return result
    }

    private fun serializeConnection(conn: Connection): Map<String, Any> {
        val chains = ArrayList<String>()
        val chainIter = conn.chain()
        while (chainIter != null && chainIter.hasNext()) {
            val tag = chainIter.next()
            if (!tag.isNullOrBlank()) chains.add(tag)
        }
        val proc = conn.processInfo
        var packageName = ""
        val pkgIter = proc?.packageNames()
        if (pkgIter != null && pkgIter.hasNext()) {
            packageName = pkgIter.next().orEmpty()
        }
        if (packageName.isBlank()) {
            packageName = proc?.userName.orEmpty()
        }
        val appName = if (packageName.isNotBlank()) {
            AndroidAppInventory.resolveAppLabel(this, packageName)
        } else {
            ""
        }
        val createdRaw = conn.createdAt
        val closedRaw = conn.closedAt
        val createdMs = if (createdRaw in 1..9_999_999_999L) createdRaw * 1000L else createdRaw
        val closedMs = if (closedRaw in 1..9_999_999_999L) closedRaw * 1000L else closedRaw

        return mapOf(
            "id" to conn.id.orEmpty(),
            "inbound" to conn.inbound.orEmpty(),
            "network" to conn.network.orEmpty(),
            "source" to conn.source.orEmpty(),
            "destination" to conn.destination.orEmpty(),
            "domain" to conn.domain.orEmpty(),
            "protocol" to conn.protocol.orEmpty(),
            "createdAtMs" to createdMs,
            "closedAtMs" to closedMs,
            "uplinkBps" to conn.uplink.coerceAtLeast(0L),
            "downlinkBps" to conn.downlink.coerceAtLeast(0L),
            "uplinkTotal" to conn.uplinkTotal.coerceAtLeast(0L),
            "downlinkTotal" to conn.downlinkTotal.coerceAtLeast(0L),
            "rule" to conn.rule.orEmpty(),
            "outbound" to conn.outbound.orEmpty(),
            "outboundType" to conn.outboundType.orEmpty(),
            "chains" to chains,
            "packageName" to packageName,
            "appName" to appName,
            "uid" to (proc?.userID ?: -1),
        )
    }

    private fun acquireWakeLock() {
        releaseWakeLock()
        runCatching {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
            val wl = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Chengliu::VpnWakeLock").apply {
                setReferenceCounted(false)
                acquire()
            }
            wakeLock = wl
        }
    }

    private fun releaseWakeLock() {
        val wl = wakeLock
        wakeLock = null
        runCatching {
            if (wl != null && wl.isHeld) {
                wl.release()
            }
        }
    }

    private fun registerScreenReceiver() {
        if (screenReceiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
        }
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(screenReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(screenReceiver, filter)
            }
            screenReceiverRegistered = true
        }
    }

    private fun unregisterScreenReceiver() {
        if (!screenReceiverRegistered) return
        screenReceiverRegistered = false
        runCatching { unregisterReceiver(screenReceiver) }
    }

    private fun failStart(state: String, message: String, generation: Long = launchGeneration.get()) {
        synchronized(lock) {
            currentState = state
            currentMessage = message
        }
        stopTunnelInternal(
            stopSelfAfter = true,
            preserveFailureState = true,
            expectedGeneration = generation,
        )
    }

    private fun stopTunnelInternal(
        stopSelfAfter: Boolean = false,
        userMessage: String = "已断开",
        preserveFailureState: Boolean = false,
        expectedGeneration: Long? = null,
    ) {
        if (expectedGeneration != null && launchGeneration.get() != expectedGeneration) {
            // A newer start/reconnect intent is already queued; tear down only the old runtime handles.
            return stopTunnelInternal(stopSelfAfter = false)
        }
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
        stopConnectionsWatcherInternal()
        unregisterScreenReceiver()
        releaseWakeLock()
        runCatching { client?.disconnect() }
        runCatching { server?.closeService() }
        runCatching { server?.close() }
        runCatching { runtime?.close() }
        val shouldStopService = stopSelfAfter &&
            (expectedGeneration == null || launchGeneration.get() == expectedGeneration)
        if (shouldStopService) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
            } else {
                @Suppress("DEPRECATION")
                runCatching { stopForeground(true) }
            }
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
            lastDownlinkTotal = 0L
            lastUplinkTotal = 0L
            lastConnectionsIn = 0
            lastConnectionsOut = 0
            lastMemoryBytes = 0L
            lastGoroutines = 0
            lastConnectionsSnapshot = emptyList()
            trafficAvailable = false
            stopping = false
        }
        emitStateEvent()
        broadcastStateChanged(this)
        if (shouldStopService) {
            mainHandler.post {
                if (expectedGeneration == null || launchGeneration.get() == expectedGeneration) {
                    stopSelf()
                }
            }
        }
    }

    private fun connectedNotificationText(): String {
        val modePrefix = when (currentClashMode) {
            "global" -> "[全局] "
            "direct" -> "[直连] "
            else -> ""
        }
        val nodePart = modePrefix + when {
            currentActiveNode.isNotBlank() -> currentActiveNode
            currentProfileName.isNotBlank() -> currentProfileName
            else -> "代理服务运行中"
        }
        if (!trafficAvailable || !showNotificationSpeedEnabled) return nodePart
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
            broadcastStateChanged(this)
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

    private fun applyClashMode(mode: String) {
        val activeClient = synchronized(lock) { commandClient }
        if (activeClient != null) {
            activeClient.setClashMode(mode)
        } else {
            val standalone = Libbox.newStandaloneCommandClient()
            try {
                standalone.setClashMode(mode)
            } finally {
                runCatching { standalone.disconnect() }
            }
        }
        currentClashMode = mode
    }

    private fun setClashModeInternal(mode: String): Map<String, Any> {
        if (currentState != STATE_RUNNING) {
            return mapOf("ok" to false, "message" to "当前未建立代理连接")
        }
        val normalized = mode.trim().lowercase()
        return try {
            applyClashMode(normalized)
            updateNotification(
                title = "澄流 · 已连接",
                content = connectedNotificationText(),
                showDisconnect = true,
            )
            emitEvent(mapOf("kind" to "clash_mode", "mode" to normalized))
            mapOf("ok" to true, "mode" to normalized)
        } catch (error: Throwable) {
            val message = error.message?.takeIf { it.isNotBlank() } ?: "切换分流模式失败"
            appendLog("warn", "实时切换分流模式失败：$message")
            mapOf("ok" to false, "message" to message)
        }
    }

    private fun resetNetworkInternal(): Map<String, Any> {
        if (currentState != STATE_RUNNING) {
            return mapOf("ok" to false, "message" to "当前未建立代理连接")
        }
        val server = synchronized(lock) { commandServer }
        val client = synchronized(lock) { commandClient }
        return try {
            runCatching { client?.closeConnections() }
            server?.resetNetwork()
            appendLog("info", "已重置网络并清理所有活跃连接")
            mapOf("ok" to true)
        } catch (error: Throwable) {
            mapOf("ok" to false, "message" to (error.message ?: "重置网络失败"))
        }
    }

    private fun closeConnectionInternal(id: String): Map<String, Any> {
        if (currentState != STATE_RUNNING || id.isBlank()) {
            return mapOf("ok" to false)
        }
        val client = synchronized(lock) { commandClient }
        return try {
            if (client != null) {
                client.closeConnection(id)
            } else {
                val standalone = Libbox.newStandaloneCommandClient()
                try {
                    standalone.closeConnection(id)
                } finally {
                    runCatching { standalone.disconnect() }
                }
            }
            mapOf("ok" to true)
        } catch (error: Throwable) {
            mapOf("ok" to false, "message" to (error.message ?: "关闭连接失败"))
        }
    }

    private fun probeOutletIpInternal(): Map<String, Any> {
        if (currentState != STATE_RUNNING) {
            return mapOf("ok" to false)
        }
        val server = synchronized(lock) { commandServer }
            ?: return mapOf("ok" to false)
        val client = runCatching { server.newHTTPClient() }.getOrNull()
            ?: return mapOf("ok" to false)
        return try {
            val req = client.newRequest()
            req.setURL("https://www.cloudflare.com/cdn-cgi/trace")
            req.setMethod("GET")
            val resp = req.execute()
            val text = resp.content?.value.orEmpty()
            var ip = ""
            var loc = ""
            for (line in text.lineSequence()) {
                val eq = line.indexOf('=')
                if (eq <= 0) continue
                val key = line.substring(0, eq).trim()
                val value = line.substring(eq + 1).trim()
                if (key == "ip" && value.isNotEmpty()) ip = value
                if (key == "loc" && value.isNotEmpty()) loc = value.uppercase()
            }
            if (ip.isNotEmpty()) {
                mapOf("ok" to true, "ip" to ip, "countryCode" to loc)
            } else {
                mapOf("ok" to false)
            }
        } catch (_: Throwable) {
            mapOf("ok" to false)
        } finally {
            runCatching { client.close() }
        }
    }

    private fun closeAllConnectionsInternal(): Map<String, Any> {
        if (currentState != STATE_RUNNING) {
            return mapOf("ok" to false)
        }
        val client = synchronized(lock) { commandClient }
        return try {
            if (client != null) {
                client.closeConnections()
            } else {
                val standalone = Libbox.newStandaloneCommandClient()
                try {
                    standalone.closeConnections()
                } finally {
                    runCatching { standalone.disconnect() }
                }
            }
            appendLog("info", "已断开全部活跃连接")
            mapOf("ok" to true)
        } catch (error: Throwable) {
            mapOf("ok" to false, "message" to (error.message ?: "关闭全部连接失败"))
        }
    }

    override fun serviceStop() {
        executor.execute {
            stopTunnelInternal(stopSelfAfter = true, userMessage = "代理核心请求停止")
        }
    }

    override fun serviceReload() {
        executor.execute {
            val server = synchronized(lock) { commandServer } ?: return@execute
            val path = lastConfigPath ?: return@execute
            val file = File(path)
            if (!file.isFile) return@execute
            runCatching {
                val text = file.readText(Charsets.UTF_8)
                Libbox.checkConfig(text)
                server.startOrReloadService(text, OverrideOptions())
                appendLog("info", "已热重载代理配置")
            }.onFailure { err ->
                appendLog("warn", "热重载代理配置失败：${err.message ?: err}")
            }
        }
    }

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
        const val ACTION_STATE_CHANGED = "dev.chengliu.chengliu.action.VPN_STATE_CHANGED"
        const val EXTRA_CONFIG_PATH = "config_path"
        const val EXTRA_PROFILE_NAME = "profile_name"
        const val EXTRA_ACTIVE_NODE = "active_node"
        const val EXTRA_ROUTING_MODE = "routing_mode"
        const val EXTRA_ALLOW_BYPASS = "allow_bypass"
        const val EXTRA_EXCLUDE_SELF = "exclude_self"
        const val EXTRA_WAKE_LOCK = "wake_lock"
        const val EXTRA_SHOW_NOTIFICATION_SPEED = "show_notification_speed"
        const val EXTRA_LAUNCH_GENERATION = "launch_generation"

        const val STATE_STOPPED = "stopped"
        const val STATE_STARTING = "starting"
        const val STATE_RUNNING = "running"
        const val STATE_CORE_UNAVAILABLE = "core_unavailable"
        const val STATE_CONFIG_UNAVAILABLE = "config_unavailable"
        const val STATE_CONFIG_INVALID = "config_invalid"
        const val STATE_PERMISSION_REQUIRED = "permission_required"
        const val STATE_START_FAILED = "start_failed"

        private const val LAUNCH_META_FILE = "last_vpn_launch.json"
        private const val NOTIFICATION_CHANNEL = "chengliu_vpn"
        private const val NOTIFICATION_ID = 1881
        private const val MAX_LOG_ENTRIES = 500
        private const val MAX_SERIALIZED_CONNECTIONS = 250
        private val ANSI_REGEX = Regex("\\u001B\\[[;\\d]*[ -/]*[@-~]")

        private val mainHandler = Handler(Looper.getMainLooper())
        private val executor: ExecutorService = Executors.newSingleThreadExecutor { runnable ->
            Thread(runnable, "chengliu-vpn").apply { isDaemon = true }
        }
        private val setupLock = Any()
        private val logLock = Any()
        private val launchLock = Any()
        private val launchGeneration = AtomicLong(0L)
        private val listeners = CopyOnWriteArraySet<(Map<String, Any>) -> Unit>()
        private val logBuffer = ArrayDeque<Map<String, Any>>()

        @Volatile
        private var libboxInitialized = false

        @Volatile
        private var activeInstance: ChengliuVpnService? = null

        @Volatile
        private var appInForeground: Boolean = true

        @Volatile
        private var connectionsWatchingRequested: Boolean = false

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
        private var currentClashMode: String = "rule"

        @Volatile
        private var startedAtMs: Long = 0L

        @Volatile
        private var lastDownloadBps: Long = 0L

        @Volatile
        private var lastUploadBps: Long = 0L

        @Volatile
        private var lastDownlinkTotal: Long = 0L

        @Volatile
        private var lastUplinkTotal: Long = 0L

        @Volatile
        private var lastConnectionsIn: Int = 0

        @Volatile
        private var lastConnectionsOut: Int = 0

        @Volatile
        private var lastMemoryBytes: Long = 0L

        @Volatile
        private var lastGoroutines: Int = 0

        @Volatile
        private var trafficAvailable: Boolean = false

        @Volatile
        private var lastConnectionsSnapshot: List<Map<String, Any>> = emptyList()

        fun currentVpnState(): String = currentState

        fun currentNodeSubtitle(): String = when {
            currentActiveNode.isNotBlank() -> currentActiveNode
            currentProfileName.isNotBlank() -> currentProfileName
            else -> "已连接"
        }

        fun addEventListener(listener: (Map<String, Any>) -> Unit) {
            listeners.add(listener)
        }

        fun removeEventListener(listener: (Map<String, Any>) -> Unit) {
            listeners.remove(listener)
        }

        private fun broadcastStateChanged(context: Context) {
            runCatching {
                val intent = Intent(ACTION_STATE_CHANGED).setPackage(context.packageName)
                context.sendBroadcast(intent)
            }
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
                    "clashMode" to currentClashMode,
                    "startedAtMs" to startedAtMs,
                ),
            )
        }

        private fun appendLog(level: String, message: String) {
            val entry = appendLogEntry(level, message, System.currentTimeMillis())
            if (appInForeground) {
                emitEvent(mapOf("kind" to "log", "entries" to listOf(entry)))
            }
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

        private fun launchMetaFile(context: Context): File =
            File(context.applicationContext.filesDir, LAUNCH_META_FILE)

        internal fun readSavedLaunch(
            context: Context,
            requireConfig: Boolean = true,
        ): SavedVpnLaunch? = synchronized(launchLock) {
            runCatching {
                val file = launchMetaFile(context)
                if (!file.isFile) return null
                val json = JSONObject(file.readText(Charsets.UTF_8))
                val configPath = json.optString("configPath")
                if (requireConfig && (configPath.isBlank() || !File(configPath).isFile)) {
                    return null
                }
                val allowedArr = json.optJSONArray("allowedAutomationPackages")
                val allowed = ArrayList<String>()
                if (allowedArr != null) {
                    for (i in 0 until allowedArr.length()) {
                        val pkg = allowedArr.optString(i).trim()
                        if (pkg.isNotEmpty()) allowed.add(pkg)
                    }
                }
                SavedVpnLaunch(
                    configPath = configPath,
                    profileName = json.optString("profileName"),
                    activeNode = json.optString("activeNode"),
                    allowBypass = json.optBoolean("allowBypass", false),
                    excludeSelf = json.optBoolean("excludeSelf", true),
                    wakeLock = json.optBoolean("wakeLock", false),
                    showNotificationSpeed = json.optBoolean("showNotificationSpeed", true),
                    autoConnectAtBoot = json.optBoolean("autoConnectAtBoot", false),
                    allowedAutomationPackages = allowed,
                )
            }.getOrNull()
        }

        private fun writeSavedLaunch(context: Context, launch: SavedVpnLaunch) {
            synchronized(launchLock) {
                runCatching {
                    val obj = JSONObject().apply {
                        put("configPath", launch.configPath)
                        put("profileName", launch.profileName)
                        put("activeNode", launch.activeNode)
                        put("allowBypass", launch.allowBypass)
                        put("excludeSelf", launch.excludeSelf)
                        put("wakeLock", launch.wakeLock)
                        put("showNotificationSpeed", launch.showNotificationSpeed)
                        put("autoConnectAtBoot", launch.autoConnectAtBoot)
                        put("allowedAutomationPackages", JSONArray(launch.allowedAutomationPackages))
                    }
                    launchMetaFile(context).writeText(obj.toString(), Charsets.UTF_8)
                }
            }
        }

        fun updateAutomationConfig(
            context: Context,
            autoConnectAtBoot: Boolean,
            allowedAutomationPackages: List<String>,
        ) {
            val existing = readSavedLaunch(context, requireConfig = false)
            val updated = SavedVpnLaunch(
                configPath = existing?.configPath.orEmpty(),
                profileName = existing?.profileName.orEmpty(),
                activeNode = existing?.activeNode.orEmpty(),
                allowBypass = existing?.allowBypass ?: false,
                excludeSelf = existing?.excludeSelf ?: true,
                wakeLock = existing?.wakeLock ?: false,
                showNotificationSpeed = existing?.showNotificationSpeed ?: true,
                autoConnectAtBoot = autoConnectAtBoot,
                allowedAutomationPackages = allowedAutomationPackages,
            )
            writeSavedLaunch(context, updated)
        }

        fun startFromSavedLaunch(context: Context): Boolean {
            val launch = readSavedLaunch(context, requireConfig = true) ?: return false
            start(
                context = context,
                configPath = launch.configPath,
                profileName = launch.profileName,
                activeNode = launch.activeNode,
                allowBypass = launch.allowBypass,
                excludeSelf = launch.excludeSelf,
                wakeLock = launch.wakeLock,
                showNotificationSpeed = launch.showNotificationSpeed,
                autoConnectAtBoot = launch.autoConnectAtBoot,
                allowedAutomationPackages = launch.allowedAutomationPackages,
            )
            return true
        }

        fun reconnectFromSavedLaunch(context: Context): Boolean =
            startFromSavedLaunch(context)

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
                "physicalIpv6Available" to AndroidLibboxPlatform.hasPhysicalIpv6DefaultRoute(context),
                "appVersion" to BuildConfig.VERSION_NAME,
                "supportedAbis" to Build.SUPPORTED_ABIS.toList(),
                "activeGroup" to currentActiveGroup,
                "activeNode" to currentActiveNode,
                "clashMode" to currentClashMode,
                "startedAtMs" to startedAtMs,
                "downloadBps" to lastDownloadBps,
                "uploadBps" to lastUploadBps,
                "downlinkTotal" to lastDownlinkTotal,
                "uplinkTotal" to lastUplinkTotal,
                "connectionsIn" to lastConnectionsIn,
                "connectionsOut" to lastConnectionsOut,
                "memoryBytes" to lastMemoryBytes,
                "goroutines" to lastGoroutines,
                "trafficAvailable" to trafficAvailable,
                "logs" to snapshotLogs(),
            )
        }

        fun start(
            context: Context,
            configPath: String?,
            profileName: String? = null,
            activeNode: String? = null,
            routingMode: String? = null,
            allowBypass: Boolean = false,
            excludeSelf: Boolean = true,
            wakeLock: Boolean = false,
            showNotificationSpeed: Boolean = true,
            autoConnectAtBoot: Boolean? = null,
            allowedAutomationPackages: List<String>? = null,
        ): Map<String, Any> {
            if (!configPath.isNullOrBlank()) {
                val existing = readSavedLaunch(context, requireConfig = false)
                writeSavedLaunch(
                    context,
                    SavedVpnLaunch(
                        configPath = configPath,
                        profileName = profileName.orEmpty(),
                        activeNode = activeNode.orEmpty(),
                        allowBypass = allowBypass,
                        excludeSelf = excludeSelf,
                        wakeLock = wakeLock,
                        showNotificationSpeed = showNotificationSpeed,
                        autoConnectAtBoot = autoConnectAtBoot ?: existing?.autoConnectAtBoot ?: false,
                        allowedAutomationPackages = allowedAutomationPackages
                            ?: existing?.allowedAutomationPackages.orEmpty(),
                    ),
                )
            }
            val gen = launchGeneration.incrementAndGet()
            val intent = Intent(context, ChengliuVpnService::class.java)
                .setAction(ACTION_START)
                .putExtra(EXTRA_CONFIG_PATH, configPath)
                .putExtra(EXTRA_PROFILE_NAME, profileName.orEmpty())
                .putExtra(EXTRA_ACTIVE_NODE, activeNode.orEmpty())
                .putExtra(EXTRA_ROUTING_MODE, routingMode)
                .putExtra(EXTRA_ALLOW_BYPASS, allowBypass)
                .putExtra(EXTRA_EXCLUDE_SELF, excludeSelf)
                .putExtra(EXTRA_WAKE_LOCK, wakeLock)
                .putExtra(EXTRA_SHOW_NOTIFICATION_SPEED, showNotificationSpeed)
                .putExtra(EXTRA_LAUNCH_GENERATION, gen)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
            return status(context)
        }

        fun stop(context: Context): Map<String, Any> {
            val stopGen = launchGeneration.get()
            val instance = activeInstance
            if (instance != null) {
                executor.execute {
                    instance.stopTunnelInternal(
                        stopSelfAfter = true,
                        userMessage = "已断开",
                        expectedGeneration = stopGen,
                    )
                }
            } else {
                context.stopService(Intent(context, ChengliuVpnService::class.java))
                currentState = STATE_STOPPED
                currentMessage = "已断开"
                startedAtMs = 0L
                lastDownloadBps = 0L
                lastUploadBps = 0L
                lastDownlinkTotal = 0L
                lastUplinkTotal = 0L
                lastConnectionsIn = 0
                lastConnectionsOut = 0
                lastMemoryBytes = 0L
                lastGoroutines = 0
                lastConnectionsSnapshot = emptyList()
                trafficAvailable = false
                emitStateEvent()
                broadcastStateChanged(context)
            }
            return status(context)
        }

        fun selectOutbound(groupTag: String, outboundTag: String): Map<String, Any> {
            val instance = activeInstance
                ?: return mapOf("ok" to false, "message" to "当前未建立代理连接")
            return instance.selectOutboundInternal(groupTag, outboundTag)
        }

        fun setClashMode(mode: String): Map<String, Any> {
            val instance = activeInstance
                ?: return mapOf("ok" to false, "message" to "当前未建立代理连接")
            return instance.setClashModeInternal(mode)
        }

        fun resetNetwork(): Map<String, Any> {
            val instance = activeInstance
                ?: return mapOf("ok" to false, "message" to "当前未建立代理连接")
            return instance.resetNetworkInternal()
        }

        fun closeConnection(id: String): Map<String, Any> {
            val instance = activeInstance ?: return mapOf("ok" to false)
            return instance.closeConnectionInternal(id)
        }

        fun closeAllConnections(): Map<String, Any> {
            val instance = activeInstance ?: return mapOf("ok" to false)
            return instance.closeAllConnectionsInternal()
        }

        fun probeOutletIp(): Map<String, Any> {
            val instance = activeInstance ?: return mapOf("ok" to false)
            return instance.probeOutletIpInternal()
        }

        fun setAppInForeground(foreground: Boolean) {
            appInForeground = foreground
            if (foreground && currentState == STATE_RUNNING) {
                emitEvent(
                    mapOf(
                        "kind" to "traffic",
                        "downloadBps" to lastDownloadBps,
                        "uploadBps" to lastUploadBps,
                        "downlinkTotal" to lastDownlinkTotal,
                        "uplinkTotal" to lastUplinkTotal,
                        "connectionsIn" to lastConnectionsIn,
                        "connectionsOut" to lastConnectionsOut,
                        "memoryBytes" to lastMemoryBytes,
                        "goroutines" to lastGoroutines,
                        "clashMode" to currentClashMode,
                        "trafficAvailable" to trafficAvailable,
                        "timestampMs" to System.currentTimeMillis(),
                    ),
                )
            }
        }

        fun setConnectionsWatching(watching: Boolean) {
            connectionsWatchingRequested = watching
            val instance = activeInstance ?: return
            executor.execute {
                if (watching) {
                    instance.startConnectionsWatcherInternal()
                } else {
                    instance.stopConnectionsWatcherInternal()
                }
            }
        }

        fun connectionsSnapshot(): List<Map<String, Any>> = lastConnectionsSnapshot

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
