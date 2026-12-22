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
import android.os.HandlerThread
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
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.NetworkInterface as JavaNetworkInterface
import java.util.concurrent.ConcurrentHashMap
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
    private val excludeSelf: Boolean = true,
    private val onUnderlyingNetworkChanged: (() -> Unit)? = null,
) : PlatformInterface {
    private data class TrackedNetwork(
        val linkProperties: LinkProperties? = null,
        val capabilities: NetworkCapabilities? = null,
    )

    private val netMonitorThread = HandlerThread("chengliu-netmon").apply { start() }
    private val netMonitorHandler = Handler(netMonitorThread.looper)
    private val dnsExecutor = Executors.newCachedThreadPool()
    private val trackedNetworks = ConcurrentHashMap<Network, TrackedNetwork>()

    private var tunFileDescriptor: ParcelFileDescriptor? = null
    private var interfaceMonitor: ConnectivityManager.NetworkCallback? = null
    private var interfaceMonitorListener: InterfaceUpdateListener? = null
    private var lastUnderlyingNetwork: Network? = null
    private var lastReportedIfName: String? = null
    private var lastReportedIfIndex: Int = -1
    private var lastReportedExpensive: Boolean? = null
    private var lastReportedNetworkSignature: String? = null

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

        val connectivity = connectivityManager()
        val underlying = defaultNetwork
            ?.takeIf { !isExcludedNetwork(connectivity, it) }
            ?: findBestPhysicalNetwork(connectivity, myInterfaceName, trackedNetworks)
        if (underlying != null) {
            defaultNetwork = underlying
            runCatching { builder.setUnderlyingNetworks(arrayOf(underlying)) }
        }

        val ipv4 = options.inet4Address.toList()
        val ipv6 = options.inet6Address.toList()
        ipv4.forEach { builder.addAddress(it.address(), it.prefix()) }
        ipv6.forEach { builder.addAddress(it.address(), it.prefix()) }

        if (options.autoRoute) {
            val dnsServers = if (options.dnsMode?.value != Libbox.DNSModeDisabled) {
                options.dnsServerAddress.toList().filter { it.isNotBlank() }
            } else {
                emptyList()
            }
            dnsServers.forEach { builder.addDnsServer(it) }

            val protectedV4 = buildList {
                ipv4.forEach { add(CidrPrefix.from(it.address(), it.prefix())) }
                dnsServers.forEach { dns ->
                    parseIpAddress(dns)?.takeIf { it is Inet4Address }?.let {
                        add(CidrPrefix.fromAddress(it, 32))
                    }
                }
            }.filterNotNull()
            val protectedV6 = buildList {
                ipv6.forEach { add(CidrPrefix.from(it.address(), it.prefix())) }
                dnsServers.forEach { dns ->
                    parseIpAddress(dns)?.takeIf { it is Inet6Address }?.let {
                        add(CidrPrefix.fromAddress(it, 128))
                    }
                }
            }.filterNotNull()

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val route4 = options.inet4RouteAddress.toList()
                val route6 = options.inet6RouteAddress.toList()
                if (route4.isNotEmpty()) route4.forEach { builder.addRoute(it.toIpPrefix()) }
                else if (ipv4.isNotEmpty()) builder.addRoute("0.0.0.0", 0)
                if (route6.isNotEmpty()) route6.forEach { builder.addRoute(it.toIpPrefix()) }
                else if (ipv6.isNotEmpty()) builder.addRoute("::", 0)

                val exclude4 = options.inet4RouteExcludeAddress.toList()
                    .mapNotNull { CidrPrefix.from(it.address(), it.prefix()) }
                subtractProtectedPrefixes(exclude4, protectedV4, maxSplitCount = 32)
                    .forEach { builder.excludeRoute(it.toIpPrefix()) }

                val exclude6 = options.inet6RouteExcludeAddress.toList()
                    .mapNotNull { CidrPrefix.from(it.address(), it.prefix()) }
                subtractProtectedPrefixes(exclude6, protectedV6, maxSplitCount = 24)
                    .forEach { builder.excludeRoute(it.toIpPrefix()) }
            } else {
                val ranges4 = options.inet4RouteRange.toList()
                val ranges6 = options.inet6RouteRange.toList()
                ranges4.forEach { builder.addRoute(it.address(), it.prefix()) }
                ranges6.forEach { builder.addRoute(it.address(), it.prefix()) }
                // Ensure TUN DNS server IPs are always routed into tun0 on Android <= 12.
                val range4Prefixes = ranges4.mapNotNull { CidrPrefix.from(it.address(), it.prefix()) }
                val range6Prefixes = ranges6.mapNotNull { CidrPrefix.from(it.address(), it.prefix()) }
                for (dns in dnsServers) {
                    val addr = parseIpAddress(dns) ?: continue
                    if (addr is Inet4Address) {
                        val host = CidrPrefix.fromAddress(addr, 32)
                        if (range4Prefixes.none { it.contains(host) }) {
                            builder.addRoute(addr, 32)
                        }
                    } else if (addr is Inet6Address) {
                        val host = CidrPrefix.fromAddress(addr, 128)
                        if (range6Prefixes.none { it.contains(host) }) {
                            builder.addRoute(addr, 128)
                        }
                    }
                }
            }

            val includePackages = options.includePackage.toList()
                .filter { it.isNotBlank() && it != service.packageName }
                .distinct()
            val excludePackages = options.excludePackage.toList()
                .filter { it.isNotBlank() }
                .distinct()
            // Android VpnService.Builder forbids mixing allowed and disallowed packages.
            // With gVisor (default), keep Chengliu outside tun0 to prevent self-routing loops.
            // With Mixed/System stack, sing-tun's kernel TCP forwarder listens inside our UID
            // without SO_BINDTODEVICE on Android, so our UID must remain inside tun0's ip rule
            // table (while upstream dials still bypass tun0 via service.protect(fd)).
            if (includePackages.isNotEmpty()) {
                includePackages.forEach { packageName ->
                    try {
                        builder.addAllowedApplication(packageName)
                    } catch (_: NameNotFoundException) {
                        // A stale per-app rule should not abort the whole tunnel.
                    }
                }
            } else {
                val disallowed = if (excludeSelf) {
                    (excludePackages + service.packageName).distinct()
                } else {
                    excludePackages.filter { it != service.packageName }
                }
                disallowed.forEach { packageName ->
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
        lastUnderlyingNetwork = underlying
        return descriptor.fd
    }

    @Synchronized
    fun closeTun() {
        runCatching { tunFileDescriptor?.close() }
        tunFileDescriptor = null
        myInterfaceName = null
        lastUnderlyingNetwork = null
    }

    @Synchronized
    fun close() {
        interfaceMonitorListener?.let { closeDefaultInterfaceMonitor(it) }
        closeTun()
        trackedNetworks.clear()
        runCatching { netMonitorThread.quitSafely() }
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
        // Seed known physical networks before registering callbacks so the very first
        // getInterfaces() / updateDefaultInterface() never sees an empty table on Android 12+.
        seedPhysicalNetworks(connectivity)
        refreshBestUnderlyingNetwork(connectivity, listener)

        // NetworkRequest.Builder() includes NET_CAPABILITY_NOT_VPN by default, so
        // Android reports only underlying physical networks and never our own tun0.
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
            .build()

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                if (interfaceMonitorListener !== listener) return
                val props = runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                val caps = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                if (isExcludedNetwork(connectivity, network, linkProperties = props, capabilities = caps)) {
                    trackedNetworks.remove(network)
                    return
                }
                recordTrackedNetwork(network, props, caps)
                refreshBestUnderlyingNetwork(connectivity, listener)
            }

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                if (interfaceMonitorListener !== listener) return
                val caps = trackedNetworks[network]?.capabilities
                    ?: runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                if (isExcludedNetwork(connectivity, network, linkProperties = linkProperties, capabilities = caps)) {
                    trackedNetworks.remove(network)
                    return
                }
                recordTrackedNetwork(network, linkProperties, caps)
                refreshBestUnderlyingNetwork(connectivity, listener)
            }

            override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                if (interfaceMonitorListener !== listener) return
                val props = trackedNetworks[network]?.linkProperties
                    ?: runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                if (isExcludedNetwork(connectivity, network, linkProperties = props, capabilities = capabilities)) {
                    trackedNetworks.remove(network)
                    return
                }
                recordTrackedNetwork(network, props, capabilities)
                refreshBestUnderlyingNetwork(connectivity, listener)
            }

            override fun onLost(network: Network) {
                if (interfaceMonitorListener !== listener) return
                trackedNetworks.remove(network)
                if (defaultNetwork != network) return
                refreshBestUnderlyingNetwork(connectivity, listener, exclude = network)
            }
        }
        interfaceMonitor = callback

        runCatching {
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> {
                    connectivity.registerBestMatchingNetworkCallback(request, callback, netMonitorHandler)
                }
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.P -> {
                    try {
                        connectivity.requestNetwork(request, callback, netMonitorHandler)
                    } catch (_: SecurityException) {
                        connectivity.registerNetworkCallback(request, callback, netMonitorHandler)
                    }
                }
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O -> {
                    connectivity.registerNetworkCallback(request, callback, netMonitorHandler)
                }
                else -> {
                    connectivity.registerNetworkCallback(request, callback)
                }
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
        lastUnderlyingNetwork = null
        lastReportedIfName = null
        lastReportedIfIndex = -1
        lastReportedExpensive = null
        lastReportedNetworkSignature = null
        trackedNetworks.clear()
        if (callback != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            runCatching { connectivityManager().unregisterNetworkCallback(callback) }
        }
    }

    override fun getInterfaces(): NetworkInterfaceIterator =
        ListNetworkInterfaceIterator(
            readInterfaces(
                context = service,
                excludedInterfaceName = myInterfaceName,
                extraNetwork = defaultNetwork,
                tracked = trackedNetworks,
            ),
        )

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

    @RequiresApi(Build.VERSION_CODES.TIRAMISU)
    private fun RoutePrefix.toIpPrefix(): IpPrefix =
        IpPrefix(InetAddress.getByName(address()), prefix())

    private fun seedPhysicalNetworks(connectivity: ConnectivityManager) {
        for (network in collectCandidateNetworks(connectivity, defaultNetwork, trackedNetworks)) {
            val props = runCatching { connectivity.getLinkProperties(network) }.getOrNull()
            val caps = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
            if (isExcludedNetwork(connectivity, network, linkProperties = props, capabilities = caps)) {
                continue
            }
            if (caps != null && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                recordTrackedNetwork(network, props, caps)
            }
        }
    }

    private fun recordTrackedNetwork(
        network: Network,
        linkProperties: LinkProperties?,
        capabilities: NetworkCapabilities?,
    ) {
        val prev = trackedNetworks[network]
        trackedNetworks[network] = TrackedNetwork(
            linkProperties = linkProperties ?: prev?.linkProperties,
            capabilities = capabilities ?: prev?.capabilities,
        )
    }

    private fun isExcludedNetwork(
        connectivity: ConnectivityManager,
        network: Network,
        linkProperties: LinkProperties? = null,
        capabilities: NetworkCapabilities? = null,
    ): Boolean {
        val caps = capabilities
            ?: trackedNetworks[network]?.capabilities
            ?: runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
        if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
            return true
        }
        val props = linkProperties
            ?: trackedNetworks[network]?.linkProperties
            ?: runCatching { connectivity.getLinkProperties(network) }.getOrNull()
        val name = props?.interfaceName
        if (!name.isNullOrBlank() && name == myInterfaceName) {
            return true
        }
        return false
    }

    private fun updateVpnUnderlyingNetworks(network: Network?) {
        if (tunFileDescriptor == null) return
        if (network == lastUnderlyingNetwork) return
        lastUnderlyingNetwork = network
        runCatching {
            service.setUnderlyingNetworks(network?.let { arrayOf(it) })
        }
    }

    @Synchronized
    private fun refreshBestUnderlyingNetwork(
        connectivity: ConnectivityManager,
        listener: InterfaceUpdateListener,
        exclude: Network? = null,
    ) {
        if (interfaceMonitorListener !== listener) return
        val best = findBestPhysicalNetwork(
            connectivity = connectivity,
            excludedInterfaceName = myInterfaceName,
            tracked = trackedNetworks,
            preferredCurrent = defaultNetwork,
            exclude = exclude,
        )
        if (best == null) {
            if (defaultNetwork != null || lastReportedIfIndex != -1) {
                defaultNetwork = null
                lastReportedIfName = null
                lastReportedIfIndex = -1
                lastReportedExpensive = null
                lastReportedNetworkSignature = null
                updateVpnUnderlyingNetworks(null)
                listener.updateDefaultInterface("", -1, false, false)
            }
            return
        }
        val cached = trackedNetworks[best]
        val props = cached?.linkProperties
            ?: runCatching { connectivity.getLinkProperties(best) }.getOrNull()
        val caps = cached?.capabilities
            ?: runCatching { connectivity.getNetworkCapabilities(best) }.getOrNull()
        if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return
        val name = props?.interfaceName
        if (name.isNullOrBlank() || name == myInterfaceName) {
            return
        }
        val index = resolveInterfaceIndex(name)
        if (index <= 0) {
            return
        }
        recordTrackedNetwork(best, props, caps)
        val networkChanged = defaultNetwork != best
        defaultNetwork = best
        updateVpnUnderlyingNetworks(best)
        val isExpensive = caps != null && !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        val signature = buildString {
            append(name)
            append('#')
            append(index)
            append('#')
            append(isExpensive)
            append('#')
            append(props.dnsServers.joinToString(",") { it.hostAddress.orEmpty() })
        }
        val shouldNotifyLibbox = name != lastReportedIfName ||
            index != lastReportedIfIndex ||
            isExpensive != lastReportedExpensive ||
            signature != lastReportedNetworkSignature
        if (shouldNotifyLibbox) {
            lastReportedIfName = name
            lastReportedIfIndex = index
            lastReportedExpensive = isExpensive
            lastReportedNetworkSignature = signature
            listener.updateDefaultInterface(name, index, isExpensive, false)
        }
        if (networkChanged) {
            onUnderlyingNetworkChanged?.invoke()
        }
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private inner class AndroidLocalDnsTransport : LocalDNSTransport {
        override fun raw(): Boolean = true

        override fun exchange(ctx: ExchangeContext, message: ByteArray) {
            val network = defaultNetwork
                ?: findBestPhysicalNetwork(connectivityManager(), myInterfaceName, trackedNetworks)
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

    private data class CidrPrefix(
        val bytes: ByteArray,
        val prefixLen: Int,
    ) {
        val isIpv6: Boolean get() = bytes.size == 16

        fun contains(other: CidrPrefix): Boolean {
            if (bytes.size != other.bytes.size || prefixLen > other.prefixLen) return false
            val fullBytes = prefixLen / 8
            for (i in 0 until fullBytes) {
                if (bytes[i] != other.bytes[i]) return false
            }
            val rem = prefixLen % 8
            if (rem > 0) {
                val mask = (0xFF shl (8 - rem)) and 0xFF
                if ((bytes[fullBytes].toInt() and mask) != (other.bytes[fullBytes].toInt() and mask)) {
                    return false
                }
            }
            return true
        }

        fun overlaps(other: CidrPrefix): Boolean = contains(other) || other.contains(this)

        fun split(): Pair<CidrPrefix, CidrPrefix> {
            val nextPrefix = prefixLen + 1
            val leftBytes = bytes.copyOf()
            val rightBytes = bytes.copyOf()
            val byteIdx = prefixLen / 8
            val bitMask = 0x80 ushr (prefixLen % 8)
            leftBytes[byteIdx] = (leftBytes[byteIdx].toInt() and bitMask.inv()).toByte()
            rightBytes[byteIdx] = (rightBytes[byteIdx].toInt() or bitMask).toByte()
            return CidrPrefix(leftBytes, nextPrefix) to CidrPrefix(rightBytes, nextPrefix)
        }

        @RequiresApi(Build.VERSION_CODES.TIRAMISU)
        fun toIpPrefix(): IpPrefix = IpPrefix(InetAddress.getByAddress(bytes), prefixLen)

        companion object {
            fun from(address: String, prefixLen: Int): CidrPrefix? {
                val inet = parseIpAddress(address) ?: return null
                return fromAddress(inet, prefixLen)
            }

            fun fromAddress(address: InetAddress, prefixLen: Int): CidrPrefix {
                val raw = address.address.copyOf()
                val maxBits = raw.size * 8
                val clamped = prefixLen.coerceIn(0, maxBits)
                for (bit in clamped until maxBits) {
                    val byteIdx = bit / 8
                    val mask = 0x80 ushr (bit % 8)
                    raw[byteIdx] = (raw[byteIdx].toInt() and mask.inv()).toByte()
                }
                return CidrPrefix(raw, clamped)
            }
        }
    }

    companion object {
        private fun parseIpAddress(raw: String): InetAddress? {
            val cleaned = raw.trim().substringBefore('%')
            if (cleaned.isEmpty()) return null
            // Avoid DNS queries for non-literal inputs.
            if (!cleaned.any { it == '.' || it == ':' }) return null
            return runCatching { InetAddress.getByName(cleaned) }.getOrNull()
        }

        private fun subtractProtectedPrefixes(
            candidates: List<CidrPrefix>,
            protectedPrefixes: List<CidrPrefix>,
            maxSplitCount: Int,
        ): List<CidrPrefix> {
            if (candidates.isEmpty() || protectedPrefixes.isEmpty()) return candidates
            var current = candidates
            for (prot in protectedPrefixes) {
                val next = ArrayList<CidrPrefix>(current.size)
                for (cidr in current) {
                    if (!cidr.overlaps(prot)) {
                        next.add(cidr)
                    } else if (prot.contains(cidr)) {
                        // Entire excluded prefix is inside protected TUN/DNS range -> drop it.
                    } else {
                        val diff = prot.prefixLen - cidr.prefixLen
                        if (diff > maxSplitCount) {
                            // Avoid flooding Android Binder/netd with >maxSplitCount split routes
                            // (e.g. IPv6 fc00::/7 minus /126); ip_is_private handles direct ULA routing.
                            continue
                        }
                        var cursor = cidr
                        while (cursor.prefixLen < prot.prefixLen) {
                            val (left, right) = cursor.split()
                            if (left.contains(prot)) {
                                next.add(right)
                                cursor = left
                            } else {
                                next.add(left)
                                cursor = right
                            }
                        }
                    }
                }
                current = next
            }
            return current
        }

        private fun collectCandidateNetworks(
            connectivity: ConnectivityManager,
            extraNetwork: Network? = null,
            tracked: Map<Network, TrackedNetwork> = emptyMap(),
        ): List<Network> {
            val ordered = LinkedHashSet<Network>()
            if (extraNetwork != null) ordered.add(extraNetwork)
            runCatching { connectivity.activeNetwork }.getOrNull()?.let { ordered.add(it) }
            ordered.addAll(tracked.keys)
            @Suppress("DEPRECATION")
            runCatching { connectivity.allNetworks.toList() }.getOrDefault(emptyList())
                .forEach { ordered.add(it) }
            return ordered.toList()
        }

        fun hasPhysicalIpv6DefaultRoute(context: Context): Boolean {
            val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return false
            val network = findBestPhysicalNetwork(connectivity, excludedInterfaceName = null)
                ?: return false
            val props = runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                ?: return false
            val hasGlobalIpv6 = props.linkAddresses.any { linkAddr ->
                val addr = linkAddr.address
                addr is Inet6Address &&
                    !addr.isAnyLocalAddress &&
                    !addr.isLoopbackAddress &&
                    !addr.isLinkLocalAddress &&
                    !addr.isMulticastAddress &&
                    !addr.isSiteLocalAddress
            }
            if (!hasGlobalIpv6) return false
            return props.routes.any { route ->
                val dest = route.destination
                dest.address is Inet6Address && dest.prefixLength == 0
            }
        }

        private fun findBestPhysicalNetwork(
            connectivity: ConnectivityManager,
            excludedInterfaceName: String?,
            tracked: Map<Network, TrackedNetwork> = emptyMap(),
            preferredCurrent: Network? = null,
            exclude: Network? = null,
        ): Network? {
            fun getCaps(network: Network): NetworkCapabilities? =
                runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                    ?: tracked[network]?.capabilities

            fun getProps(network: Network): LinkProperties? =
                runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                    ?: tracked[network]?.linkProperties

            fun isUsable(network: Network): Boolean {
                if (network == exclude) return false
                val caps = getCaps(network) ?: return false
                if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) return false
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return false
                val props = getProps(network) ?: return false
                val name = props.interfaceName ?: return false
                return name.isNotBlank() && name != excludedInterfaceName && resolveInterfaceIndex(name) > 0
            }

            val candidates = collectCandidateNetworks(connectivity, preferredCurrent, tracked)
                .filter(::isUsable)
            if (candidates.isEmpty()) return null

            val active = runCatching { connectivity.activeNetwork }.getOrNull()
            return candidates.maxByOrNull { network ->
                val caps = getCaps(network)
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
                if (network == active) score += 15
                if (network == preferredCurrent) score += 5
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
            extraNetwork: Network? = null,
            tracked: Map<Network, TrackedNetwork> = emptyMap(),
        ): List<NetworkInterface> {
            val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
            val networks = collectCandidateNetworks(connectivity, extraNetwork, tracked)
            val seenNames = HashSet<String>()
            return networks.mapNotNull { network ->
                val cached = tracked[network]
                val linkProperties = runCatching { connectivity.getLinkProperties(network) }.getOrNull()
                    ?: cached?.linkProperties
                    ?: return@mapNotNull null
                val capabilities = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
                    ?: cached?.capabilities
                    ?: return@mapNotNull null
                if (capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) {
                    return@mapNotNull null
                }
                val name = linkProperties.interfaceName ?: return@mapNotNull null
                if (name.isBlank() || name == excludedInterfaceName || !seenNames.add(name)) {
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
            // ConnectivityManager only reports active physical networks here;
            // always keep IFF_UP|IFF_RUNNING even if Android 11+ SELinux denies
            // JavaNetworkInterface.isUp(), otherwise sing-box filters the NIC out.
            var flags = OsConstants.IFF_UP or OsConstants.IFF_RUNNING
            if (iface == null) {
                return flags or OsConstants.IFF_MULTICAST
            }
            if (runCatching { iface.isLoopback }.getOrDefault(false)) {
                flags = flags or OsConstants.IFF_LOOPBACK
            }
            if (runCatching { iface.isPointToPoint }.getOrDefault(false)) {
                flags = flags or OsConstants.IFF_POINTOPOINT
            }
            if (runCatching { iface.supportsMulticast() }.getOrDefault(true)) {
                flags = flags or OsConstants.IFF_MULTICAST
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
