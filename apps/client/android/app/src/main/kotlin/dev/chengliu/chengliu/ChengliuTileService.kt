package dev.chengliu.chengliu

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.VpnService
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.annotation.RequiresApi

/**
 * Android Quick Settings tile for one-tap VPN connect/disconnect from the
 * notification shade without launching the full Flutter UI.
 */
@RequiresApi(Build.VERSION_CODES.N)
class ChengliuTileService : TileService() {
    private var receiverRegistered = false

    private val stateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            refreshTile()
        }
    }

    override fun onCreate() {
        super.onCreate()
        registerStateReceiver()
    }

    override fun onDestroy() {
        unregisterStateReceiver()
        super.onDestroy()
    }

    override fun onTileAdded() {
        super.onTileAdded()
        refreshTile()
    }

    override fun onStartListening() {
        super.onStartListening()
        registerStateReceiver()
        refreshTile()
    }

    override fun onStopListening() {
        super.onStopListening()
    }

    override fun onClick() {
        super.onClick()
        val state = ChengliuVpnService.currentVpnState()
        if (state == ChengliuVpnService.STATE_STARTING) {
            return
        }
        if (state == ChengliuVpnService.STATE_RUNNING) {
            ChengliuVpnService.stop(this)
            refreshTile()
            return
        }
        val prepared = VpnService.prepare(this) == null
        val launch = ChengliuVpnService.readSavedLaunch(this)
        if (!prepared || launch == null) {
            val openApp = Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                val pending = android.app.PendingIntent.getActivity(
                    this,
                    1889,
                    openApp,
                    android.app.PendingIntent.FLAG_UPDATE_CURRENT or android.app.PendingIntent.FLAG_IMMUTABLE,
                )
                startActivityAndCollapse(pending)
            } else {
                @Suppress("DEPRECATION")
                startActivityAndCollapse(openApp)
            }
            return
        }
        ChengliuVpnService.startFromSavedLaunch(this)
        refreshTile()
    }

    private fun refreshTile() {
        val tile = qsTile ?: return
        val state = ChengliuVpnService.currentVpnState()
        val hasConfig = ChengliuVpnService.readSavedLaunch(this) != null
        tile.label = "澄流"
        tile.state = when {
            state == ChengliuVpnService.STATE_RUNNING -> Tile.STATE_ACTIVE
            state == ChengliuVpnService.STATE_STARTING -> Tile.STATE_ACTIVE
            !hasConfig -> Tile.STATE_UNAVAILABLE
            else -> Tile.STATE_INACTIVE
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.subtitle = when (state) {
                ChengliuVpnService.STATE_RUNNING -> ChengliuVpnService.currentNodeSubtitle()
                ChengliuVpnService.STATE_STARTING -> "正在连接"
                else -> if (hasConfig) "未连接" else "请先打开应用"
            }
        }
        runCatching { tile.updateTile() }
    }

    private fun registerStateReceiver() {
        if (receiverRegistered) return
        val filter = IntentFilter(ChengliuVpnService.ACTION_STATE_CHANGED)
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(stateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(stateReceiver, filter)
            }
            receiverRegistered = true
        }
    }

    private fun unregisterStateReceiver() {
        if (!receiverRegistered) return
        receiverRegistered = false
        runCatching { unregisterReceiver(stateReceiver) }
    }
}
