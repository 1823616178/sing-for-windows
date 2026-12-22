package dev.chengliu.chengliu

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
import android.util.LruCache
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap

/**
 * Native Android helpers for Per-App Proxy enumeration, icon caching, Wi-Fi
 * SSID lookup, battery optimization status, and task visibility control.
 */
internal object AndroidAppInventory {
    private val labelCache = ConcurrentHashMap<String, String>()
    private val iconCache = LruCache<String, ByteArray>(160)

    fun listInstalledApps(context: Context): Map<String, Any> {
        val pm = context.packageManager
        val selfPkg = context.packageName
        val packages = runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getInstalledPackages(PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                pm.getInstalledPackages(0)
            }
        }.getOrDefault(emptyList())

        val apps = ArrayList<Map<String, Any>>(packages.size)
        for (info in packages) {
            val pkg = info.packageName
            if (pkg.isBlank() || pkg == selfPkg) continue
            val appInfo = info.applicationInfo
            val label = runCatching {
                appInfo?.loadLabel(pm)?.toString()?.trim()
            }.getOrNull().takeUnless { it.isNullOrBlank() } ?: pkg
            val isSystem = appInfo != null &&
                (appInfo.flags and ApplicationInfo.FLAG_SYSTEM) != 0
            labelCache[pkg] = label
            apps.add(
                mapOf(
                    "packageName" to pkg,
                    "appName" to label,
                    "isSystem" to isSystem,
                ),
            )
        }
        return mapOf(
            "apps" to apps,
            "permissionRestricted" to (packages.size <= 1),
        )
    }

    fun resolveAppLabel(context: Context, packageName: String): String {
        if (packageName.isBlank()) return ""
        labelCache[packageName]?.let { return it }
        val pm = context.packageManager
        val label = runCatching {
            val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                pm.getApplicationInfo(
                    packageName,
                    PackageManager.ApplicationInfoFlags.of(0),
                )
            } else {
                @Suppress("DEPRECATION")
                pm.getApplicationInfo(packageName, 0)
            }
            pm.getApplicationLabel(info).toString().trim()
        }.getOrNull().takeUnless { it.isNullOrBlank() } ?: packageName
        labelCache[packageName] = label
        return label
    }

    fun getAppIconPng(context: Context, packageName: String): ByteArray? {
        if (packageName.isBlank()) return null
        iconCache.get(packageName)?.let { return it }
        return runCatching {
            val drawable = context.packageManager.getApplicationIcon(packageName)
            val bitmap = drawableToBitmap(drawable, 64)
            val out = ByteArrayOutputStream()
            bitmap.compress(Bitmap.CompressFormat.PNG, 90, out)
            val bytes = out.toByteArray()
            if (bytes.isNotEmpty()) {
                iconCache.put(packageName, bytes)
            }
            bytes
        }.getOrNull()
    }

    private fun drawableToBitmap(drawable: Drawable, sizePx: Int): Bitmap {
        if (drawable is BitmapDrawable && drawable.bitmap != null) {
            val src = drawable.bitmap
            if (src.width <= sizePx && src.height <= sizePx) {
                return src
            }
            return Bitmap.createScaledBitmap(src, sizePx, sizePx, true)
        }
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, canvas.width, canvas.height)
        drawable.draw(canvas)
        return bitmap
    }

    fun setExcludeFromRecents(activity: Activity, exclude: Boolean): Boolean = runCatching {
        val manager = activity.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
            ?: return false
        for (task in manager.appTasks) {
            task.setExcludeFromRecents(exclude)
        }
        true
    }.getOrDefault(false)

    fun isIgnoringBatteryOptimizations(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
            ?: return true
        return runCatching { pm.isIgnoringBatteryOptimizations(context.packageName) }
            .getOrDefault(true)
    }

    fun requestIgnoreBatteryOptimizations(activity: Activity): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return runCatching {
            val intent = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:${activity.packageName}"),
            )
            activity.startActivity(intent)
            true
        }.getOrElse {
            openAppSettings(activity)
        }
    }

    fun openAppSettings(activity: Activity): Boolean = runCatching {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:${activity.packageName}"),
        ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        activity.startActivity(intent)
        true
    }.getOrDefault(false)

    fun readWifiInfo(context: Context): Pair<String, String> = runCatching {
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && cm != null) {
            val networks = cm.allNetworks
            for (network in networks) {
                val caps = cm.getNetworkCapabilities(network) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) continue
                if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) continue
                val info = caps.transportInfo as? WifiInfo
                if (info != null) {
                    val parsed = sanitizeWifiInfo(info)
                    if (parsed.first.isNotEmpty() || parsed.second.isNotEmpty()) {
                        return parsed
                    }
                }
            }
        }
        val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
        @Suppress("DEPRECATION")
        val info = wm?.connectionInfo
        if (info != null) sanitizeWifiInfo(info) else ("" to "")
    }.getOrDefault("" to "")

    private fun sanitizeWifiInfo(info: WifiInfo): Pair<String, String> {
        val rawSsid = info.ssid.orEmpty().trim()
        val ssid = if (rawSsid == "<unknown ssid>" || rawSsid == "0x") {
            ""
        } else {
            rawSsid.removePrefix("\"").removeSuffix("\"")
        }
        val rawBssid = info.bssid.orEmpty().trim()
        val bssid = if (rawBssid.equals("02:00:00:00:00:00", ignoreCase = true)) {
            ""
        } else {
            rawBssid
        }
        return ssid to bssid
    }

    fun systemStatus(context: Context, excludeFromRecents: Boolean): Map<String, Any> {
        val (ssid, _) = readWifiInfo(context)
        return mapOf(
            "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizations(context),
            "activeWifiSsid" to ssid,
            "excludeFromRecents" to excludeFromRecents,
            "androidSdkInt" to Build.VERSION.SDK_INT,
        )
    }
}
