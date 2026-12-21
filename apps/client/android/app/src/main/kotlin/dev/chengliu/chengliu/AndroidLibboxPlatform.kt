package dev.chengliu.chengliu

import android.content.Context
import android.content.pm.PackageManager.NameNotFoundException
import android.net.ConnectivityManager
import android.net.IpPrefix
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.Process
import io.nekohasekai.libbox.BridgeOptions
import io.nekohasekai.libbox.BridgeSession
import io.nekohasekai.libbox.ConnectionOwner
import io.nekohasekai.libbox.InterfaceUpdateListener
import io.nekohasekai.libbox.LocalDNSTransport
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.NetworkInterface
import io.nekohasekai.libbox.NetworkInterfaceIterator
import io.nekohasekai.libbox.NeighborUpdateListener
import io.nekohasekai.libbox.Notification
import io.nekohasekai.libbox.PlatformInterface
import io.nekohasekai.libbox.PlatformUser
import io.nekohasekai.libbox.RoutePrefix
import io.nekohasekai.libbox.RoutePrefixIterator
import io.nekohasekai.libbox.ShellSession
import io.nekohasekai.libbox.StringIterator
import io.nekohasekai.libbox.TunOptions
import io.nekohasekai.libbox.WIFIState
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InterfaceAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface as JavaNetworkInterface

/**
 * Android's platform half of sing-box's libbox bridge.
 *
 * The Go runtime owns packet processing. Android owns the VPN permission,
 * Builder, ParcelFileDescriptor and the protection of upstream sockets.
 */
internal class AndroidLibboxPlatform(
    private val service: ChengliuVpnService,
) : PlatformInterface {
    private var tunFileDescriptor: ParcelFileDescriptor? = null
    private var interfaceMonitor: ConnectivityManager.NetworkCallback? = null
    private var interfaceMonitorListener: InterfaceUpdateListener? = null

    override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

    override fun autoDetectInterfaceControl(fd: Int) {
        check(service.protect(fd)) { "android: failed to protect upstream socket" }
    }

    @Synchronized
    override fun openTun(options: TunOptions): Int {
        check(VpnService.prepare(service) == null) { "android: missing vpn permission" }
        closeTun()

        val builder = service.Builder()
            .setSession("澄流")
            .setMtu(options.mtu)

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }

        val ipv4 = options.inet4Address.toList()
        val ipv6 = options.inet6Address.toList()
        ipv4.forEach { builder.addAddress(it.address(), it.prefix()) }
        ipv6.forEach { builder.addAddress(it.address(), it.prefix()) }

        if (options.autoRoute) {
            if (options.dnsMode?.value != io.nekohasekai.libbox.Libbox.DNSModeDisabled) {
                options.dnsServerAddress.toList().forEach { builder.addDnsServer(it) }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val route4 = options.inet4RouteAddress.toList()
                val route6 = options.inet6RouteAddress.toList()
                if (route4.isNotEmpty()) route4.forEach { builder.addRoute(it.toIpPrefix()) }
                else if (ipv4.isNotEmpty()) builder.addRoute("0.0.0.0", 0)
                if (route6.isNotEmpty()) route6.forEach { builder.addRoute(it.toIpPrefix()) }
                else if (ipv6.isNotEmpty()) builder.addRoute("::", 0)
                options.inet4RouteExcludeAddress.toList().forEach { builder.excludeRoute(it.toIpPrefix()) }
                options.inet6RouteExcludeAddress.toList().forEach { builder.excludeRoute(it.toIpPrefix()) }
            } else {
                options.inet4RouteRange.toList().forEach { builder.addRoute(it.address(), it.prefix()) }
                options.inet6RouteRange.toList().forEach { builder.addRoute(it.address(), it.prefix()) }
            }
            options.includePackage.toList().forEach { packageName ->
                try {
                    builder.addAllowedApplication(packageName)
                } catch (_: NameNotFoundException) {
                    // A stale per-app rule should not abort the whole tunnel.
                }
            }
            options.excludePackage.toList().forEach { packageName ->
                try {
                    builder.addDisallowedApplication(packageName)
                } catch (_: NameNotFoundException) {
                    // A stale per-app rule should not abort the whole tunnel.
                }
            }
        }

        if (options.isHTTPProxyEnabled && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setHttpProxy(
                ProxyInfo.buildDirectProxy(
                    options.httpProxyServer,
                    options.httpProxyServerPort,
                    options.httpProxyBypassDomain.toList(),
                ),
            )
        }

        val descriptor = builder.establish()
            ?: error("android: the application is not prepared or is revoked")
        tunFileDescriptor = descriptor
        return descriptor.fd
    }

    @Synchronized
    fun closeTun() {
        tunFileDescriptor?.close()
        tunFileDescriptor = null
    }

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String,
        sourcePort: Int,
        destinationAddress: String,
        destinationPort: Int,
    ): ConnectionOwner {
        val uid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val owner = service.getSystemService(Context.CONNECTIVITY_SERVICE)
                .let { it as ConnectivityManager }
                .getConnectionOwnerUid(
                    ipProtocol,
                    InetSocketAddress(sourceAddress, sourcePort),
                    InetSocketAddress(destinationAddress, destinationPort),
                )
            check(owner != Process.INVALID_UID) {
                "android: connection owner not found"
            }
            owner
        } else {
            Libbox.findConnectionOwner(
                ipProtocol,
                sourceAddress,
                sourcePort,
                destinationAddress,
                destinationPort,
            ).userId
        }
        val packages = service.packageManager.getPackagesForUid(uid)?.toList().orEmpty()
        return ConnectionOwner().apply {
            userId = uid
            userName = packages.firstOrNull() ?: ""
            processPath = ""
            setAndroidPackageNames(ListStringIterator(packages))
        }
    }

    @Synchronized
    override fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        interfaceMonitorListener?.let(::closeDefaultInterfaceMonitor)
        interfaceMonitorListener = listener
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.N) return

        val connectivity = service.getSystemService(Context.CONNECTIVITY_SERVICE)
            as ConnectivityManager
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: android.net.Network) {
                if (interfaceMonitorListener !== listener) return
                notifyDefaultInterface(connectivity, network, listener)
            }

            override fun onLost(network: android.net.Network) {
                if (interfaceMonitorListener !== listener) return
                if (connectivity.activeNetwork == network) {
                    listener.updateDefaultInterface("", -1, false, false)
                }
            }
        }
        interfaceMonitor = callback
        runCatching {
            connectivity.registerDefaultNetworkCallback(callback)
            connectivity.activeNetwork?.let {
                notifyDefaultInterface(connectivity, it, listener)
            }
        }.onFailure {
            interfaceMonitor = null
            interfaceMonitorListener = null
        }
    }

    @Synchronized
    override fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener) {
        if (listener !== interfaceMonitorListener) return
        val callback = interfaceMonitor
        interfaceMonitor = null
        interfaceMonitorListener = null
        if (callback != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val connectivity = service.getSystemService(Context.CONNECTIVITY_SERVICE)
                as ConnectivityManager
            runCatching { connectivity.unregisterNetworkCallback(callback) }
        }
    }

    override fun getInterfaces(): NetworkInterfaceIterator =
        ListNetworkInterfaceIterator(readInterfaces(service))

    override fun underNetworkExtension(): Boolean = false

    override fun underAppStore(): Boolean = false

    override fun includeAllNetworks(): Boolean = false

    override fun readWIFIState(): WIFIState = WIFIState("", "")

    override fun clearDNSCache() = Unit

    override fun sendNotification(notification: Notification) = Unit

    override fun cancelNotification(identifier: String, typeID: Int) = Unit

    override fun startNeighborMonitor(listener: NeighborUpdateListener) = Unit

    override fun closeNeighborMonitor(listener: NeighborUpdateListener) = Unit

    override fun registerMyInterface(name: String) = Unit

    override fun usePlatformShell(): Boolean = false

    override fun checkPlatformShell() = Unit

    override fun openShellSession(
        user: PlatformUser,
        command: String,
        environ: StringIterator,
        term: String,
        rows: Int,
        cols: Int,
    ): ShellSession = throw UnsupportedOperationException("android shell is not enabled")

    override fun lookupUser(username: String): PlatformUser =
        throw UnsupportedOperationException("android user lookup is not enabled")

    override fun lookupSFTPServer(): String =
        throw UnsupportedOperationException("android SFTP is not enabled")

    override fun readSystemSSHHostKey(): String =
        throw UnsupportedOperationException("android SSH host key is not enabled")

    override fun tailscaleHostname(): String = "${Build.MANUFACTURER} ${Build.MODEL}"

    override fun usePlatformBridge(): Boolean = false

    override fun createBridge(options: BridgeOptions): BridgeSession =
        throw UnsupportedOperationException("android bridge mode is not enabled")

    override fun localDNSTransport(): LocalDNSTransport? = null

    private fun RoutePrefix.toIpPrefix(): IpPrefix =
        IpPrefix(InetAddress.getByName(address()), prefix())

    private fun notifyDefaultInterface(
        connectivity: ConnectivityManager,
        network: android.net.Network,
        listener: InterfaceUpdateListener,
    ) {
        val name = connectivity.getLinkProperties(network)?.interfaceName
        if (name.isNullOrBlank()) {
            listener.updateDefaultInterface("", -1, false, false)
            return
        }
        val index = runCatching { JavaNetworkInterface.getByName(name)?.index ?: -1 }
            .getOrDefault(-1)
        listener.updateDefaultInterface(name, index, false, false)
    }

    private class ListStringIterator(
        private val values: List<String>,
    ) : StringIterator {
        private var index = 0

        override fun hasNext(): Boolean = index < values.size

        override fun len(): Int = values.size

        override fun next(): String = values[index++]
    }

    private class ListRoutePrefixIterator(
        private val values: List<RoutePrefix>,
    ) : RoutePrefixIterator {
        private var index = 0

        override fun hasNext(): Boolean = index < values.size

        override fun next(): RoutePrefix = values[index++]
    }

    private class ListNetworkInterfaceIterator(
        private val values: List<NetworkInterface>,
    ) : NetworkInterfaceIterator {
        private var index = 0

        override fun hasNext(): Boolean = index < values.size

        override fun next(): NetworkInterface = values[index++]
    }

    companion object {
        private fun readInterfaces(context: Context): List<NetworkInterface> {
            val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val javaInterfaces = JavaNetworkInterface.getNetworkInterfaces()?.toList().orEmpty()
            return connectivity.allNetworks.mapNotNull { network ->
                val linkProperties = connectivity.getLinkProperties(network) ?: return@mapNotNull null
                val capabilities = connectivity.getNetworkCapabilities(network) ?: return@mapNotNull null
                val name = linkProperties.interfaceName ?: return@mapNotNull null
                val javaInterface = javaInterfaces.firstOrNull { it.name == name }
                val result = NetworkInterface()
                result.setIndex(javaInterface?.index ?: 0)
                result.setMTU(javaInterface?.mtu ?: 0)
                result.setName(name)
                result.setAddresses(ListStringIterator(javaInterface?.interfaceAddresses.orEmpty().map { it.toPrefix() }))
                result.setDNSServer(ListStringIterator(linkProperties.dnsServers.mapNotNull(InetAddress::getHostAddress)))
                result.setGateway(ListStringIterator(
                    linkProperties.routes
                        .filter { it.destination.prefixLength == 0 }
                        .mapNotNull { it.gateway?.hostAddress },
                ))
                result.setMetered(!capabilities.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
                result
            }
        }

        private fun InterfaceAddress.toPrefix(): String =
            if (address is Inet6Address) {
                "${Inet6Address.getByAddress(address.address).hostAddress}/$networkPrefixLength"
            } else {
                "${address.hostAddress}/$networkPrefixLength"
            }
    }
}

private fun io.nekohasekai.libbox.StringIterator.toList(): List<String> {
    val result = ArrayList<String>(len())
    while (hasNext()) result += next()
    return result
}

private fun io.nekohasekai.libbox.RoutePrefixIterator.toList(): List<RoutePrefix> {
    val result = ArrayList<RoutePrefix>()
    while (hasNext()) result += next()
    return result
}

