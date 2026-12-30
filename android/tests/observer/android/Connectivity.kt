package android.net

import android.os.Build
import android.os.Handler
import android.net.wifi.WifiManager
import java.net.InetAddress

enum class Network(val networkHandle: Long, val transport: Int) {
    WIFI(1, NetworkCapabilities.TRANSPORT_WIFI),
    OTHER_WIFI(4, NetworkCapabilities.TRANSPORT_WIFI),
    MOBILE(2, NetworkCapabilities.TRANSPORT_CELLULAR),
    VPN(3, NetworkCapabilities.TRANSPORT_VPN),
}

class NetworkRequest(private val required: Set<Int>) {
    fun matches(network: Network) = required.all(NetworkCapabilities(network.transport)::hasCapability)

    class Builder {
        private val required = mutableSetOf(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
        fun addCapability(value: Int) = apply { required += value }
        fun addTransportType(value: Int) = apply { check(value == NetworkCapabilities.TRANSPORT_WIFI) }
        fun build() = NetworkRequest(required.toSet())
    }
}

data class LinkAddress(val address: InetAddress, val prefixLength: Int, val flags: Int = 0)

class LinkProperties(
    val dnsServers: List<InetAddress> = emptyList(),
    val linkAddresses: List<LinkAddress> = emptyList(),
)

class ConnectivityManager {
    open class NetworkCallback(val flags: Int = 0) {
        companion object {
            const val FLAG_INCLUDE_LOCATION_INFO = 1
        }

        open fun onAvailable(network: Network) {}
        open fun onLosing(network: Network, maxMsToLive: Int) {}
        open fun onLost(network: Network) {}
        open fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {}
        open fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {}
    }

    var beforeCall: (String) -> Unit = {}
    var locationGranted = true
    val wifi = WifiManager { beforeCall("connectionInfo") }
    var wifiCallback: NetworkCallback? = null
        private set
    var latestDefault: NetworkCallback? = null
        private set
    var activeNetwork: Network? = Network.VPN
        get() {
            beforeCall("activeNetwork")
            return field
        }
    private val listeners = mutableSetOf<NetworkCallback>()
    private var preferred: Network? = null
    private var all: NetworkCallback? = null
    val primary get() = listeners.first()

    val candidates = object : NetworkCallback() {
        override fun onAvailable(network: Network) {
            all?.onAvailable(network)
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            all?.onLinkPropertiesChanged(network, linkProperties)
            if (preferred == network) listeners.forEach { it.onLinkPropertiesChanged(network, linkProperties) }
        }

        override fun onLost(network: Network) {
            all?.onLost(network)
            if (preferred == network) {
                preferred = null
                listeners.forEach { it.onLost(network) }
            }
        }

        override fun onLosing(network: Network, maxMsToLive: Int) {
            all?.onLosing(network, maxMsToLive)
            if (preferred == network) listeners.forEach { it.onLosing(network, maxMsToLive) }
        }
    }

    val best = object : NetworkCallback() {
        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            if (network != preferred) {
                preferred = network
                listeners.forEach { it.onAvailable(network) }
            }
            listeners.forEach { it.onLinkPropertiesChanged(network, linkProperties) }
        }
    }

    fun getNetworkCapabilities(network: Network): NetworkCapabilities? {
        beforeCall("getNetworkCapabilities")
        return NetworkCapabilities(network.transport)
    }

    fun getLinkProperties(network: Network): LinkProperties? {
        beforeCall("getLinkProperties")
        return LinkProperties()
    }

    private fun checkPhysical(request: NetworkRequest) {
        check(request.matches(Network.WIFI) && request.matches(Network.MOBILE))
        check(!request.matches(Network.VPN))
    }

    fun registerNetworkCallback(request: NetworkRequest, callback: NetworkCallback) {
        checkPhysical(request)
        all = callback
    }

    fun registerNetworkCallback(request: NetworkRequest, callback: NetworkCallback, handler: Handler) {
        check(Build.VERSION.SDK_INT >= 31 && callback.flags == NetworkCallback.FLAG_INCLUDE_LOCATION_INFO)
        beforeCall("registerNetworkCallback")
        check(wifiCallback == null)
        wifiCallback = callback
    }

    fun registerBestMatchingNetworkCallback(request: NetworkRequest, callback: NetworkCallback, handler: Handler) {
        check(Build.VERSION.SDK_INT >= 31)
        checkPhysical(request)
        listeners.add(callback)
    }

    fun requestNetwork(request: NetworkRequest, callback: NetworkCallback, handler: Handler) {
        check(Build.VERSION.SDK_INT in 28..30)
        checkPhysical(request)
        listeners.add(callback)
    }

    fun registerDefaultNetworkCallback(callback: NetworkCallback, handler: Handler) {
        check(Build.VERSION.SDK_INT in 26..27)
        listeners.add(callback)
    }

    fun registerDefaultNetworkCallback(callback: NetworkCallback) {
        beforeCall("registerDefaultNetworkCallback")
        latestDefault = callback
        if (Build.VERSION.SDK_INT < 26) listeners.add(callback)
    }

    fun unregisterNetworkCallback(callback: NetworkCallback) {
        if (wifiCallback === callback) wifiCallback = null
        if (latestDefault === callback) latestDefault = null
        listeners.remove(callback)
    }
}
