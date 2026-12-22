package dev.chengliu.chengliu

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build

/**
 * Broadcast receiver for external automation tools (Tasker, MacroDroid, etc.).
 *
 * On Android 14+ (API 34+), sender package names are validated against the
 * user's configured allowlist (`allowedAutomationPackages`). When no allowlist
 * is configured on API 34+, external broadcasts are rejected unless sent by
 * this application itself.
 */
class ChengliuAutomationReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        val meta = ChengliuVpnService.readSavedLaunch(context, requireConfig = false)
        val allowed = meta?.allowedAutomationPackages.orEmpty()
        // Default-deny across all Android versions when no automation package is allowlisted.
        if (allowed.isEmpty()) return

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val sender = sentFromPackage ?: return
            if (sender != context.packageName && !allowed.contains(sender)) {
                return
            }
        }
        when (action) {
            ACTION_CONNECT -> {
                if (VpnService.prepare(context) == null) {
                    ChengliuVpnService.startFromSavedLaunch(context)
                }
            }
            ACTION_DISCONNECT -> {
                ChengliuVpnService.stop(context)
            }
            ACTION_RECONNECT -> {
                if (VpnService.prepare(context) == null) {
                    ChengliuVpnService.reconnectFromSavedLaunch(context)
                }
            }
        }
    }

    companion object {
        const val ACTION_CONNECT = "dev.chengliu.chengliu.action.CONNECT"
        const val ACTION_DISCONNECT = "dev.chengliu.chengliu.action.DISCONNECT"
        const val ACTION_RECONNECT = "dev.chengliu.chengliu.action.RECONNECT"
    }
}
