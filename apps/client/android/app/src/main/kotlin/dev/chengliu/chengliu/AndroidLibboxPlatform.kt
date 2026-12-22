package dev.chengliu.chengliu

import android.content.Context
import android.content.pm.PackageManager.NameNotFoundException
import android.net.ConnectivityManager
import android.net.DnsResolver
import android.net.IpPrefix
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.ProxyInfo
import android.net.VpnService
import android.os.Build
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.Process
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import androidx.annotation.RequiresApi
import io.nekohasekai.libbox.BridgeOptions
import io.nekohasekai.libbox.BridgeSession
import io.nekohasekai.libbox.ConnectionOwner
import io.nekohasekai.libbox.ExchangeContext
import io.nekohasekai.libbox.Func
import io.nekohasekai.libbox.InterfaceUpdateListener
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.LocalDNSTransport
import io.nekohasekai.libbox.NeighborUpdateListener
import io.nekohasekai.libbox.NetworkInterface
import io.nekohasekai.libbox.NetworkInterfaceIterator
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
import java.net.InetSocketAddress
import java.net.NetworkInterface as JavaNetworkInterface
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Android's platform half of sing-box's libbox bridge.
 *
 * The Go runtime owns packet processing. Android owns the VPN permission,
 * Builder, ParcelFileDescriptor, underlying physical network monitoring,
 * socket protection for upstream dials, and system DNS bridging.
 */
internal class AndroidLibboxPlatform(
    private val service: ChengliuVpnService,
    private val allowBypass: Boolean = false,
    private val onUnderlyingNetworkChanged: (() -> Unit)? = null,
) : PlatformInterface {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val dnsExecutor = Executors.newCachedThreadPool()

    private var tunFileDescriptor: ParcelFileDescriptor? = null
    private var interfaceMonitor: ConnectivityManager.NetworkCallback? = null
    private var interfaceMonitorListener: InterfaceUpdateListener? = null

    @Volatile
    private var defaultNetwork: Network? = null

    @Volatile
    private var myInterfaceName: String? = null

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

        if (allowBypass) {
            builder.allowBypass()
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }

        val underlying = defaultNetwork ?: findBestPhysicalNetwork(connectivityManager(), myInterfaceName)
        if (underlying != null) {
            defaultNetwork = underlying
            runCatching { builder.setUnderlyingNetworks(arrayOf(underlying)) }
        }

        val ipv4 = options.inet4Address.toList()
        val ipv6 = options.inet6Address.toList()
        ipv4.forEach { builder.addAddress(it.address(), it.prefix()) }
        ipv6.forEach { builder.addAddress(it.address(), it.prefix()) }

        if (options.autoRoute) {
            if (options.dnsMode?.value != Libbox.DNSModeDisabled) {
                options.dnsServerAddress.toList()
                    .filter { it.isNotBlank() }
                    .forEach { builder.addDnsServer(it) }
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
            val includePackages = options.includePackage.toList()
                .filter { it.isNotBlank() && it != service.packageName }
            val excludePackages = options.excludePackage.toList()
                .filter { it.isNotBlank() }
            // Android VpnService.Builder forbids mixing allowed and disallowed packages.
            if (includePackages.isNotEmpty()) {
                includePackages.forEach { packageName ->
                    try {
                        builder.addAllowedApplication(packageName)
                    } catch (_: NameNotFoundException) {
                        // A stale per-app rule should not abort the whole tunnel.
                    }
                }
            } else {
                excludePackages.forEach { packageName ->
                    try {
                        builder.addDisallowedApplication(packageName)
                    } catch (_: NameNotFoundException) {
                        // A stale per-app rule should not abort the whole tunnel.
                    }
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
        runCatching { tunFileDescriptor?.close() }
        tunFileDescriptor = null
        myInterfaceName = null
    }

    @Synchronized
    fun close() {
        interfaceMonitorListener?.let { closeDefaultInterfaceMonitor(it) }
        closeTun()
        dnsExecutor.shutdownNow()
    }

    override fun findConnectionOwner(
        ipProtocol: Int,
        sourceAddress: String,
        sourcePort: Int,
        destinationAddress: String,
        destinationPort: Int,
    ): ConnectionOwner {
        val uid = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val owner = connectivityManager().getConnectionOwnerUid(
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

        val connectivity = connectivityManager()
        // NetworkRequest.Builder() includes NET_CAPABILITY_NOT_VPN by default, so
        // Android reports only underlying physical networks and never our own tun0.
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
            .build()

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (interfaceMonitorListener !== listener) return
                if (isExcludedNetwork(connectivity, network)) return
                updateActiveUnderlyingNetwork(connectivity, network, listener)
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                if (interfaceMonitorListener !== listener) return
                if (isExcludedNetwork(connectivity, network, linkProperties = linkProperties)) return
                if (defaultNetwork == null || defaultNetwork == network) {
                    updateActiveUnderlyingNetwork(
                        connectivity,
                        network,
                        listener,
                        linkProperties = linkProperties,
                    )
                }
            }

            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                if (interfaceMonitorListener !== listener) return
                if (isExcludedNetwork(connectivity, network, capabilities = capabilities)) return
                if (defaultNetwork == null || defaultNetwork == network) {
                    updateActiveUnderlyingNetwork(
                        connectivity,
                        network,
                        listener,
                        capabilities = capabilities,
                    )
                }
            }

            override fun onLost(network: Network) {
                if (interfaceMonitorListener !== listener) return
                if (defaultNetwork != network) return
                val fallback = findBestPhysicalNetwork(connectivity, myInterfaceName, exclude = network)
                if (fallback != null) {
                    updateActiveUnderlyingNetwork(connectivity, fallback, listener)
                } else {
                    defaultNetwork = null
                    updateVpnUnderlyingNetworks(null)
                    listener.updateDefaultInterface("", -1, false, false)
                }
            }
        }
        interfaceMonitor = callback

        runCatching {
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> {
                    connectivity.registerBestMatchingNetworkCallback(request, callback, mainHandler)
                }
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.P -> {
                    try {
                        connectivity.requestNetwork(request, callback, mainHandler)
                    } catch (_: SecurityException) {
                        connectivity.registerNetworkCallback(request, callback, mainHandler)
                    }
                }
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O -> {
                    connectivity.registerNetworkCallback(request, callback, mainHandler)
                }
                else -> {
                    connectivity.registerNetworkCallback(request, callback)
                }
            }
            findBestPhysicalNetwork(connectivity, myInterfaceName)?.let { initial ->
                updateActiveUnderlyingNetwork(connectivity, initial, listener)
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
        defaultNetwork = null
        if (callback != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            runCatching { connectivityManager().unregisterNetworkCallback(callback) }
        }
    }

    override fun getInterfaces(): NetworkInterfaceIterator =
        ListNetworkInterfaceIterator(readInterfaces(service, myInterfaceName))

    override fun underNetworkExtension(): Boolean = false

    override fun underAppStore(): Boolean = false

    override fun includeAllNetworks(): Boolean = false

    override fun readWIFIState(): WIFIState {
        val (ssid, bssid) = AndroidAppInventory.readWifiInfo(service)
        return WIFIState(ssid, bssid)
    }

    override fun clearDNSCache() = Unit

    override fun sendNotification(notification: Notification) = Unit

    override fun cancelNotification(identifier: String, typeID: Int) = Unit

    override fun startNeighborMonitor(listener: NeighborUpdateListener) = Unit

    override fun closeNeighborMonitor(listener: NeighborUpdateListener) = Unit

    override fun registerMyInterface(name: String) {
        myInterfaceName = name.takeIf { it.isNotBlank() }
    }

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

    override fun localDNSTransport(): LocalDNSTransport? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            AndroidLocalDnsTransport()
        } else {
            null
        }

    private fun connectivityManager(): ConnectivityManager =
        service.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

    private fun RoutePrefix.toIpPrefix(): IpPrefix =
        IpPrefix(InetAddress.getByName(address()), prefix())

    private fun isExcludedNetwork(
        connectivity: ConnectivityManager,
        network: Network,
        linkProperties: LinkProperties? = null,
        capabilities: NetworkCapabilities? = null,
    ): Boolean {
        val caps = capabilities ?: runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
        if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
            return true
        }
        val props = linkProperties ?: runCatching { connectivity.getLinkProperties(network) }.getOrNull()
        val name = props?.interfaceName
        if (!name.isNullOrBlank() && name == myInterfaceName) {
            return true
        }
        return false
    }

    private fun updateVpnUnderlyingNetworks(network: Network?) {
        if (tunFileDescriptor == null) return
        runCatching {
            service.setUnderlyingNetworks(network?.let { arrayOf(it) })
        }
    }

    private fun updateActiveUnderlyingNetwork(
        connectivity: ConnectivityManager,
        network: Network,
        listener: InterfaceUpdateListener,
        linkProperties: LinkProperties? = null,
        capabilities: NetworkCapabilities? = null,
    ) {
        val props = linkProperties ?: runCatching { connectivity.getLinkProperties(network) }.getOrNull()
        val caps = capabilities ?: runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
        if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
        val name = props?.interfaceName
        if (name.isNullOrBlank() || name == myInterfaceName) {
            return
        }
        val index = resolveInterfaceIndex(name)
        if (index <= 0) {
            return
        }
        defaultNetwork = network
        updateVpnUnderlyingNetworks(network)
        val isExpensive = caps != null && !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        listener.updateDefaultInterface(name, index, isExpensive, false)
        onUnderlyingNetworkChanged?.invoke()
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private inner class AndroidLocalDnsTransport : LocalDNSTransport {
        override fun raw(): Boolean = true

        override fun exchange(ctx: ExchangeContext, message: ByteArray) {
            val network = defaultNetwork ?: findBestPhysicalNetwork(connectivityManager(), myInterfaceName)
            if (network == null) {
                ctx.errnoCode(OsConstants.ENETUNREACH)
                return
            }
            val signal = CancellationSignal()
            val latch = CountDownLatch(1)
            val completed = AtomicBoolean(false)
            ctx.onCancel(
                Func {
                    signal.cancel()
                    if (completed.compareAndSet(false, true)) {
                        latch.countDown()
                    }
                },
            )
            try {
                DnsResolver.getInstance().rawQuery(
                    network,
                    message,
                    DnsResolver.FLAG_NO_CACHE_LOOKUP,
                    dnsExecutor,
                    signal,
                    object : DnsResolver.Callback<ByteArray> {
                        override fun onAnswer(answer: ByteArray, rcode: Int) {
                            if (completed.compareAndSet(false, true)) {
                                try {
                                    ctx.rawSuccess(answer)
                                } finally {
                                    latch.countDown()
                                }
                            }
                        }

                        override fun onError(error: DnsResolver.DnsException) {
                            if (completed.compareAndSet(false, true)) {
                                try {
                                    val cause = error.cause
                                    if (cause is ErrnoException) {
                                        ctx.errnoCode(cause.errno)
                                    } else {
                                        // RcodeServerFailure (2) when Android DnsResolver fails without errno.
                                        ctx.errorCode(2)
                                    }
                                } finally {
                                    latch.countDown()
                                }
                            }
                        }
                    },
                )
            } catch (_: Throwable) {
                if (completed.compareAndSet(false, true)) {
                    ctx.errnoCode(OsConstants.ECANCELED)
                    latch.countDown()
                }
                return
            }
            val finished = runCatching { latch.await(10, TimeUnit.SECONDS) }.getOrDefault(false)
            if (!finished && completed.compareAndSet(false, true)) {
                signal.cancel()
                ctx.errnoCode(OsConstants.ETIMEDOUT)
            }
        }

        override fun lookup(ctx: ExchangeContext, network: String, domain: String) {
            throw UnsupportedOperationException("raw DNS transport is enabled")
        }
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
        private fun findBestPhysicalNetwork(
            connectivity: ConnectivityManager,
            excludedInterfaceName: String?,
            exclude: Network? = null,
        ): Network? {
            fun isUsable(network: Network): Boolean {
                if (network == exclude) return false
                val caps = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                    ?: return false
                if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return false
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return false
                val props = runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                    ?: return false
                val name = props.interfaceName ?: return false
                return name.isNotBlank() && name != excludedInterfaceName
            }

            val active = runCatching { connectivity.activeNetwork }.getOrNull()
            if (active != null && isUsable(active)) {
                return active
            }

            val all = runCatching { connectivity.allNetworks.toList() }.getOrDefault(emptyList())
            return all
                .filter(::isUsable)
                .maxByOrNull { network ->
                    val caps = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                    var score = 0
                    if (caps != null) {
                        if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) score += 100
                        if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)) score += 20
                        score += when {
                            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 30
                            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 20
                            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 10
                            else -> 0
                        }
                    }
                    score
                }
        }

        private fun resolveInterfaceIndex(
            name: String,
            javaInterface: JavaNetworkInterface? = null,
        ): Int {
            val osIndex = runCatching { Os.if_nametoindex(name) }.getOrDefault(0)
            if (osIndex > 0) return osIndex
            val javaIndex = runCatching {
                (javaInterface ?: JavaNetworkInterface.getByName(name))?.index ?: 0
            }.getOrDefault(0)
            return if (javaIndex > 0) javaIndex else -1
        }

        private fun readInterfaces(
            context: Context,
            excludedInterfaceName: String?,
        ): List<NetworkInterface> {
            val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val networks = runCatching { connectivity.allNetworks.toList() }.getOrDefault(emptyList())
            return networks.mapNotNull { network ->
                val linkProperties = runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                    ?: return@mapNotNull null
                val capabilities = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                    ?: return@mapNotNull null
                if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                    return@mapNotNull null
                }
                val name = linkProperties.interfaceName ?: return@mapNotNull null
                if (name.isBlank() || name == excludedInterfaceName) {
                    return@mapNotNull null
                }
                val javaInterface = runCatching { JavaNetworkInterface.getByName(name) }.getOrNull()
                val index = resolveInterfaceIndex(name, javaInterface)
                if (index <= 0) {
                    return@mapNotNull null
                }
                val mtu = (if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) linkProperties.mtu else 0)
                    .takeIf { it > 0 }
                    ?: runCatching { javaInterface?.mtu ?: 0 }.getOrDefault(0).takeIf { it > 0 }
                    ?: 1500

                // Prefer ConnectivityManager's LinkProperties.linkAddresses because
                // Android 11+ SELinux restricts Java NetworkInterface enumeration.
                val linkAddresses = linkProperties.linkAddresses.mapNotNull { linkAddr ->
                    runCatching { formatAddressPrefix(linkAddr.address, linkAddr.prefixLength) }.getOrNull()
                }
                val addresses = if (linkAddresses.isNotEmpty()) {
                    linkAddresses
                } else {
                    javaInterface?.interfaceAddresses.orEmpty().mapNotNull {
                        runCatching { formatAddressPrefix(it.address, it.networkPrefixLength.toInt()) }.getOrNull()
                    }
                }

                val result = NetworkInterface()
                result.setIndex(index)
                result.setMTU(mtu)
                result.setName(name)
                result.setType(
                    when {
                        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> Libbox.InterfaceTypeWIFI
                        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> Libbox.InterfaceTypeCellular
                        capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> Libbox.InterfaceTypeEthernet
                        else -> Libbox.InterfaceTypeOther
                    },
                )
                result.setFlags(interfaceFlags(javaInterface))
                result.setAddresses(ListStringIterator(addresses))
                result.setDNSServer(
                    ListStringIterator(linkProperties.dnsServers.mapNotNull(InetAddress::getHostAddress)),
                )
                result.setGateway(
                    ListStringIterator(
                        linkProperties.routes
                            .filter { it.destination.prefixLength == 0 }
                            .mapNotNull { it.gateway?.takeUnless(InetAddress::isAnyLocalAddress)?.hostAddress },
                    ),
                )
                result.setMetered(!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED))
                result
            }
        }

        private fun interfaceFlags(iface: JavaNetworkInterface?): Int {
            if (iface == null) {
                return OsConstants.IFF_UP or OsConstants.IFF_RUNNING or OsConstants.IFF_MULTICAST
            }
            var flags = 0
            if (runCatching { iface.isUp }.getOrDefault(false)) {
                flags = flags or OsConstants.IFF_UP or OsConstants.IFF_RUNNING
            }
            if (runCatching { iface.isLoopback }.getOrDefault(false)) {
                flags = flags or OsConstants.IFF_LOOPBACK
            }
            if (runCatching { iface.isPointToPoint }.getOrDefault(false)) {
                flags = flags or OsConstants.IFF_POINTOPOINT
            }
            if (runCatching { iface.supportsMulticast() }.getOrDefault(false)) {
                flags = flags or OsConstants.IFF_MULTICAST
            }
            if (flags == 0) {
                flags = OsConstants.IFF_UP or OsConstants.IFF_RUNNING or OsConstants.IFF_MULTICAST
            }
            return flags
        }

        private fun formatAddressPrefix(address: InetAddress, prefixLength: Int): String =
            if (address is Inet6Address) {
                "${Inet6Address.getByAddress(address.address).hostAddress}/$prefixLength"
            } else {
                "${address.hostAddress}/$prefixLength"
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
