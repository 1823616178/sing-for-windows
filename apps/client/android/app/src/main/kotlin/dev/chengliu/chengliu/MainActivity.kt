package dev.chengliu.chengliu

import android.app.Activity
import android.content.Intent
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingPermissionResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            VPN_CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(ChengliuVpnService.status(this))
                "requestPermission" -> requestVpnPermission(result)
                "start" -> {
                    val configPath = call.argument<String>("configPath")
                    result.success(ChengliuVpnService.start(this, configPath))
                }
                "stop" -> result.success(ChengliuVpnService.stop(this))
                else -> result.notImplemented()
            }
        }
    }

    private fun requestVpnPermission(result: MethodChannel.Result) {
        val intent = android.net.VpnService.prepare(this)
        if (intent == null) {
            result.success(true)
            return
        }
        pendingPermissionResult = result
        startActivityForResult(intent, VPN_PERMISSION_REQUEST)
    }

    @Deprecated("Deprecated in Android SDK, retained for VPN permission compatibility")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != VPN_PERMISSION_REQUEST) return
        val result = pendingPermissionResult ?: return
        pendingPermissionResult = null
        result.success(resultCode == Activity.RESULT_OK)
    }

    companion object {
        private const val VPN_CHANNEL = "dev.chengliu.chengliu/vpn"
        private const val VPN_PERMISSION_REQUEST = 1882
    }
}
