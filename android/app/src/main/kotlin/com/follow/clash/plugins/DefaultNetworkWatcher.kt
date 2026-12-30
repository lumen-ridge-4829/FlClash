package com.follow.clash.plugins

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import com.follow.clash.service.NetworkObserver
import com.follow.clash.service.dialableAddresses

data class NetworkLink(val network: Long, val addresses: Set<String>)

data class NetworkPath(
    val default: Long?,
    val link: NetworkLink?,
    val wifi: Boolean,
    val vpn: Boolean,
)

// Under a VPN the default network is the tunnel, which stays whatever switches underneath.
fun linkOf(vpn: Boolean, own: NetworkLink?, underlying: NetworkLink?, observed: NetworkLink?) =
    if (vpn) underlying ?: observed else own

// Android repeats the capabilities callback for signal strength and bandwidth estimates.
class NetworkReports(private val onChanged: (Map<String, Boolean>) -> Unit) {
    private var seen: Pair<NetworkPath, Boolean>? = null

    // A captive portal login changes nothing but validation, and what failed before it can pass now.
    fun offer(path: NetworkPath, validated: Boolean) {
        val previous = seen
        seen = path to validated
        if (previous?.first == path && (previous.second || !validated)) return
        onChanged(mapOf("wifi" to path.wifi, "vpn" to path.vpn))
    }

    fun reset() {
        seen = null
    }
}

class DefaultNetworkWatcher(
    private val connectivity: ConnectivityManager,
    private val onChanged: (Map<String, Boolean>) -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private var subscription: NetworkSubscription? = null

    fun start() {
        if (subscription != null) return
        val next = NetworkSubscription(connectivity) { source, state ->
            main.post { if (source === subscription) onChanged(state) }
        }
        subscription = next
        networkHandler.post { next.start() }
    }

    fun stop() {
        val previous = subscription ?: return
        subscription = null
        networkHandler.post { previous.stop() }
    }
}

private val networkHandler by lazy {
    Handler(HandlerThread("DefaultNetwork").apply { start() }.looper)
}

// `activeNetwork` can name the previous default for seconds after the callbacks moved on.
private class NetworkSubscription(
    private val connectivity: ConnectivityManager,
    onChanged: (NetworkSubscription, Map<String, Boolean>) -> Unit,
) {
    private val reports = NetworkReports { onChanged(this, it) }
    private val report = Runnable(::offer)
    private val physicalChanged: () -> Unit = { schedule() }
    private var registered = false
    private var watchingUnderlying = false

    @Volatile
    private var known = false

    @Volatile
    private var current: Pair<Network, NetworkCapabilities>? = null

    @Volatile
    private var own: NetworkLink? = null

    @Volatile
    private var underlying: NetworkLink? = null

    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) = schedule()

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            current = network to capabilities
            known = true
            schedule()
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            own = linkFrom(network, linkProperties)
            schedule()
        }

        override fun onLost(network: Network) {
            if (current?.first == network) current = null
            known = true
            schedule()
        }
    }

    private val underlyingCallback = object : ConnectivityManager.NetworkCallback() {
        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            underlying = linkFrom(network, linkProperties)
            schedule()
        }

        override fun onLost(network: Network) {
            if (underlying?.network == network.networkHandle) underlying = null
            schedule()
        }
    }

    fun start() {
        try {
            val active = connectivity.activeNetwork
            current = active?.let { network ->
                connectivity.getNetworkCapabilities(network)?.let { network to it }
            }
            known = active == null || current != null
            own = active?.let { network ->
                connectivity.getLinkProperties(network)?.let { linkFrom(network, it) }
            }
        } catch (error: Exception) {
            Log.w("FlClash", "Unable to read the default network: ${error.javaClass.simpleName}")
        }
        register()
        NetworkObserver.addListener(physicalChanged)
        networkHandler.post(report)
    }

    fun stop() {
        NetworkObserver.removeListener(physicalChanged)
        networkHandler.removeCallbacks(report)
        networkHandler.removeCallbacks(retry)
        if (watchingUnderlying) {
            runCatching { connectivity.unregisterNetworkCallback(underlyingCallback) }
        }
        if (registered) runCatching { connectivity.unregisterNetworkCallback(callback) }
    }

    private var retries = 0
    private val retry = Runnable(::register)

    private fun register() {
        if (!registered) {
            runCatching { connectivity.registerDefaultNetworkCallback(callback) }
                .onSuccess { registered = true }
                .onFailure { Log.w("FlClash", "Unable to watch the default network: ${it.javaClass.simpleName}") }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !watchingUnderlying) {
            runCatching {
                val request = NetworkRequest.Builder()
                    .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                    .build()
                connectivity.registerBestMatchingNetworkCallback(request, underlyingCallback, networkHandler)
            }.onSuccess { watchingUnderlying = true }
                .onFailure { Log.w("FlClash", "Unable to watch the underlying network: ${it.javaClass.simpleName}") }
        }
        if ((!registered || Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && !watchingUnderlying) && retries < 3) {
            networkHandler.postDelayed(retry, SETTLE_MILLIS shl retries++)
        }
    }

    private fun linkFrom(network: Network, linkProperties: LinkProperties) = NetworkLink(
        network.networkHandle,
        dialableAddresses(linkProperties),
    )

    private fun schedule() {
        networkHandler.removeCallbacks(report)
        networkHandler.postDelayed(report, SETTLE_MILLIS)
    }

    private fun offer() {
        if (!known) return
        val (network, capabilities) = current ?: (null to null)
        fun has(transport: Int) = capabilities?.hasTransport(transport) == true
        val handle = network?.networkHandle
        val vpn = has(NetworkCapabilities.TRANSPORT_VPN)
        val observed = NetworkObserver.physical?.let {
            NetworkLink(it.network.networkHandle, it.addresses)
        }
        reports.offer(
            NetworkPath(
                default = handle,
                link = linkOf(vpn, own?.takeIf { it.network == handle }, underlying, observed),
                wifi = has(NetworkCapabilities.TRANSPORT_WIFI) ||
                    has(NetworkCapabilities.TRANSPORT_WIFI_AWARE),
                vpn = vpn,
            ),
            validated = capabilities?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true,
        )
    }
}

private const val SETTLE_MILLIS = 500L
