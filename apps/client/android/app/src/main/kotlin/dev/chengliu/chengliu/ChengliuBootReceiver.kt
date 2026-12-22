package dev.chengliu.chengliu

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.VpnService

/**
 * Starts the saved VPN profile automatically on device boot when enabled in
 * mobile system settings and VPN permission is already granted.
 */
class ChengliuBootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action ?: return
        if (action != Intent.ACTION_BOOT_COMPLETED && action != Intent.ACTION_MY_PACKAGE_REPLACED) {
            return
        }
        val launch = ChengliuVpnService.readSavedLaunch(context) ?: return
        if (!launch.autoConnectAtBoot) return
        if (VpnService.prepare(context) != null) return
        ChengliuVpnService.startFromSavedLaunch(context)
    }
}
