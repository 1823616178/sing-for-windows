package dev.chengliu.chengliu

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "chengliu-bridge").apply { isDaemon = true }
    }
    private val probeExecutor = Executors.newCachedThreadPool { runnable ->
        Thread(runnable, "chengliu-probe").apply { isDaemon = true }
    }

    private val pendingVpnPermissionResults = mutableListOf<MethodChannel.Result>()
    private val pendingNotificationPermissionResults = mutableListOf<MethodChannel.Result>()
    private var pendingSaveResult: MethodChannel.Result? = null
    private var pendingSaveContent: String? = null
    private var eventListener: ((Map<String, Any>) -> Unit)? = null
    private var excludeFromRecentsState = false

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            VPN_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(ChengliuVpnService.status(this))
                "requestPermission" -> requestVpnPermission(result)
                "requestNotificationPermission" -> requestNotificationPermission(result)
                "start" -> {
                    val configPath = call.argument<String>("configPath")
                    val profileName = call.argument<String>("profileName")
                    val activeNode = call.argument<String>("activeNode")
                    val allowBypass = call.argument<Boolean>("allowBypass") ?: false
                    val excludeSelf = call.argument<Boolean>("excludeSelf") ?: true
                    val wakeLock = call.argument<Boolean>("wakeLock") ?: false
                    val showNotificationSpeed =
                        call.argument<Boolean>("showNotificationSpeed") ?: true
                    val autoConnectAtBoot = call.argument<Boolean>("autoConnectAtBoot")
                    val allowedAutomationPackages =
                        (call.argument<List<*>>("allowedAutomationPackages"))
                            ?.mapNotNull { it?.toString()?.trim() }
                            ?.filter { it.isNotEmpty() }
                    result.success(
                        ChengliuVpnService.start(
                            context = this,
                            configPath = configPath,
                            profileName = profileName,
                            activeNode = activeNode,
                            routingMode = call.argument<String>("routingMode"),
                            allowBypass = allowBypass,
                            excludeSelf = excludeSelf,
                            wakeLock = wakeLock,
                            showNotificationSpeed = showNotificationSpeed,
                            autoConnectAtBoot = autoConnectAtBoot,
                            allowedAutomationPackages = allowedAutomationPackages,
                        ),
                    )
                }
                "stop" -> result.success(ChengliuVpnService.stop(this))
                "selectOutbound" -> {
                    val groupTag = call.argument<String>("groupTag").orEmpty()
                    val outboundTag = call.argument<String>("outboundTag").orEmpty()
                    ioExecutor.execute {
                        val response = ChengliuVpnService.selectOutbound(groupTag, outboundTag)
                        mainHandler.post { result.success(response) }
                    }
                }
                "setClashMode" -> {
                    val mode = call.argument<String>("mode").orEmpty()
                    ioExecutor.execute {
                        val response = ChengliuVpnService.setClashMode(mode)
                        mainHandler.post { result.success(response) }
                    }
                }
                "resetNetwork" -> {
                    ioExecutor.execute {
                        val response = ChengliuVpnService.resetNetwork()
                        mainHandler.post { result.success(response) }
                    }
                }
                "closeConnection" -> {
                    val id = call.argument<String>("id").orEmpty()
                    ioExecutor.execute {
                        val response = ChengliuVpnService.closeConnection(id)
                        mainHandler.post { result.success(response) }
                    }
                }
                "closeAllConnections" -> {
                    ioExecutor.execute {
                        val response = ChengliuVpnService.closeAllConnections()
                        mainHandler.post { result.success(response) }
                    }
                }
                "probeOutletIp" -> {
                    probeExecutor.execute {
                        val response = ChengliuVpnService.probeOutletIp()
                        mainHandler.post { result.success(response) }
                    }
                }
                "setAppInForeground" -> {
                    val foreground = call.argument<Boolean>("foreground") ?: true
                    ChengliuVpnService.setAppInForeground(foreground)
                    result.success(true)
                }
                "setConnectionsWatching" -> {
                    val watching = call.argument<Boolean>("watching") ?: false
                    ChengliuVpnService.setConnectionsWatching(watching)
                    result.success(true)
                }
                "getConnectionsSnapshot" -> {
                    result.success(ChengliuVpnService.connectionsSnapshot())
                }
                "listInstalledApps" -> {
                    val ctx = applicationContext
                    ioExecutor.execute {
                        val response = AndroidAppInventory.listInstalledApps(ctx)
                        mainHandler.post { result.success(response) }
                    }
                }
                "getAppIcon" -> {
                    val packageName = call.argument<String>("packageName").orEmpty()
                    val ctx = applicationContext
                    ioExecutor.execute {
                        val bytes = AndroidAppInventory.getAppIconPng(ctx, packageName)
                        mainHandler.post { result.success(bytes) }
                    }
                }
                "getSystemStatus" -> {
                    result.success(
                        AndroidAppInventory.systemStatus(this, excludeFromRecentsState),
                    )
                }
                "setExcludeFromRecents" -> {
                    val exclude = call.argument<Boolean>("exclude") ?: false
                    excludeFromRecentsState = exclude
                    result.success(AndroidAppInventory.setExcludeFromRecents(this, exclude))
                }
                "requestIgnoreBatteryOptimizations" -> {
                    result.success(AndroidAppInventory.requestIgnoreBatteryOptimizations(this))
                }
                "openAppSettings" -> {
                    result.success(AndroidAppInventory.openAppSettings(this))
                }
                "updateAutomationConfig" -> {
                    val autoConnectAtBoot = call.argument<Boolean>("autoConnectAtBoot") ?: false
                    val allowed = (call.argument<List<*>>("allowedAutomationPackages"))
                        ?.mapNotNull { it?.toString()?.trim() }
                        ?.filter { it.isNotEmpty() }
                        .orEmpty()
                    val ctx = applicationContext
                    ioExecutor.execute {
                        ChengliuVpnService.updateAutomationConfig(ctx, autoConnectAtBoot, allowed)
                        mainHandler.post { result.success(true) }
                    }
                }
                "clearLogs" -> {
                    ioExecutor.execute {
                        ChengliuVpnService.clearLogs()
                        mainHandler.post { result.success(true) }
                    }
                }
                "checkConfig" -> {
                    val configJson = call.argument<String>("configJson").orEmpty()
                    val ctx = applicationContext
                    ioExecutor.execute {
                        val response = ChengliuVpnService.checkConfig(ctx, configJson)
                        mainHandler.post { result.success(response) }
                    }
                }
                "openUrl" -> {
                    val url = call.argument<String>("url").orEmpty()
                    result.success(openExternalUrl(url))
                }
                "installApk" -> {
                    val apkPath = call.argument<String>("apkPath").orEmpty()
                    result.success(installDownloadedApk(apkPath))
                }
                "saveTextFile" -> {
                    val suggestedName = call.argument<String>("suggestedName") ?: "Chengliu-logs.txt"
                    val content = call.argument<String>("content").orEmpty()
                    launchSaveTextFile(suggestedName, content, result)
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            VPN_EVENTS_CHANNEL,
        ).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    detachEventListener()
                    if (events == null) return
                    val listener: (Map<String, Any>) -> Unit = { event ->
                        events.success(event)
                    }
                    eventListener = listener
                    ChengliuVpnService.addEventListener(listener)
                }

                override fun onCancel(arguments: Any?) {
                    detachEventListener()
                }
            },
        )
    }

    override fun onDestroy() {
        detachEventListener()
        ioExecutor.shutdown()
        probeExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun detachEventListener() {
        eventListener?.let { ChengliuVpnService.removeEventListener(it) }
        eventListener = null
    }

    private fun requestVpnPermission(result: MethodChannel.Result) {
        val intent = android.net.VpnService.prepare(this)
        if (intent == null) {
            result.success(true)
            return
        }
        val shouldLaunch = pendingVpnPermissionResults.isEmpty()
        pendingVpnPermissionResults.add(result)
        if (shouldLaunch) {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, VPN_PERMISSION_REQUEST)
        }
    }

    private fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
            result.success(true)
            return
        }
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS)
            == PackageManager.PERMISSION_GRANTED
        ) {
            result.success(true)
            return
        }
        val shouldRequest = pendingNotificationPermissionResults.isEmpty()
        pendingNotificationPermissionResults.add(result)
        if (shouldRequest) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST,
            )
        }
    }

    private fun openExternalUrl(rawUrl: String): Boolean {
        val uri = runCatching { Uri.parse(rawUrl.trim()) }.getOrNull() ?: return false
        val scheme = uri.scheme?.lowercase()
        if (scheme != "https" && scheme != "http") return false
        return runCatching {
            startActivity(
                Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
            )
            true
        }.getOrDefault(false)
    }

    private fun installDownloadedApk(apkPath: String): Map<String, Any> {
        val updatesRoot = File(filesDir, "updates").canonicalFile
        val apkFile = runCatching { File(apkPath).canonicalFile }.getOrNull()
        if (apkFile == null ||
            !apkFile.isFile ||
            !apkFile.name.endsWith(".apk", ignoreCase = true) ||
            !apkFile.path.startsWith(updatesRoot.path + File.separator)
        ) {
            return mapOf("launched" to false, "message" to "未找到有效的安装包文件")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            !packageManager.canRequestPackageInstalls()
        ) {
            runCatching {
                startActivity(
                    Intent(
                        Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                        Uri.parse("package:$packageName"),
                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
            }
            return mapOf(
                "launched" to false,
                "needsPermission" to true,
                "message" to "请先在系统设置中允许「澄流」安装未知应用，返回后再点击安装",
            )
        }
        return runCatching {
            val uri = FileProvider.getUriForFile(this, "$packageName.fileprovider", apkFile)
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(intent)
            mapOf("launched" to true)
        }.getOrElse { error ->
            mapOf("launched" to false, "message" to (error.message ?: "无法拉起系统安装程序"))
        }
    }

    private fun launchSaveTextFile(
        suggestedName: String,
        content: String,
        result: MethodChannel.Result,
    ) {
        if (pendingSaveResult != null) {
            result.success(false)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "text/plain"
            putExtra(Intent.EXTRA_TITLE, suggestedName)
        }
        pendingSaveResult = result
        pendingSaveContent = content
        runCatching {
            @Suppress("DEPRECATION")
            startActivityForResult(intent, SAVE_TEXT_FILE_REQUEST)
        }.onFailure {
            pendingSaveResult = null
            pendingSaveContent = null
            result.error("save_failed", it.message ?: "无法打开系统文件保存窗口", null)
        }
    }

    @Deprecated("Deprecated in Android SDK, retained for VPN permission compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        when (requestCode) {
            VPN_PERMISSION_REQUEST -> {
                val granted = resultCode == Activity.RESULT_OK
                val callbacks = pendingVpnPermissionResults.toList()
                pendingVpnPermissionResults.clear()
                callbacks.forEach { it.success(granted) }
            }
            SAVE_TEXT_FILE_REQUEST -> {
                val callback = pendingSaveResult
                val content = pendingSaveContent
                pendingSaveResult = null
                pendingSaveContent = null
                if (callback == null) return
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null || content == null) {
                    callback.success(false)
                    return
                }
                ioExecutor.execute {
                    val saved = runCatching {
                        contentResolver.openOutputStream(uri)?.use { stream ->
                            stream.write("\uFEFF$content".toByteArray(Charsets.UTF_8))
                            stream.flush()
                        } ?: error("无法写入目标文件")
                        true
                    }.getOrDefault(false)
                    mainHandler.post { callback.success(saved) }
                }
            }
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != NOTIFICATION_PERMISSION_REQUEST) return
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        val callbacks = pendingNotificationPermissionResults.toList()
        pendingNotificationPermissionResults.clear()
        callbacks.forEach { it.success(granted) }
    }

    companion object {
        private const val VPN_CHANNEL = "dev.chengliu.chengliu/vpn"
        private const val VPN_EVENTS_CHANNEL = "dev.chengliu.chengliu/vpn_events"
        private const val VPN_PERMISSION_REQUEST = 1882
        private const val NOTIFICATION_PERMISSION_REQUEST = 1883
        private const val SAVE_TEXT_FILE_REQUEST = 1884
    }
}
