package com.follow.clash

import android.Manifest
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.core.content.getSystemService
import com.follow.clash.common.GlobalState
import com.follow.clash.service.NetworkObserver

internal object WifiSsidMonitor {
    private const val DEBOUNCE_MILLIS = 500L
    private const val MAX_RETRIES = 3
    private const val HANDOVER_MILLIS = 3_500L

    private sealed interface Reading {
        data object Unavailable : Reading
        data object OutsideWifi : Reading
        data class Wifi(val network: Network, val ssid: String?) : Reading
    }

    private val handler by lazy {
        Handler(HandlerThread("WifiSsidMonitor").apply { start() }.looper)
    }
    private val connectivity get() = GlobalState.application.getSystemService<ConnectivityManager>()
    private val ssids = mutableMapOf<Network, String>()
    private val pendingLookups = mutableListOf<(String?) -> Unit>()
    private var wifiCallback: ConnectivityManager.NetworkCallback? = null
    private var policyRequested = false
    private var lastReport: Reading? = null
    private var listener: ((String?) -> Unit)? = null
    private var retries = 0
    private val evaluateRunnable = Runnable { evaluate() }
    private val lookupTimeout = Runnable { evaluate(timedOut = true) }
    private var handoverNetwork: Network? = null
    private var handoverExpired = false
    private val handoverTimeout = Runnable {
        handoverExpired = true
        evaluate()
    }
    private val physicalListener: () -> Unit = { handler.post { networkChanged() } }

    fun setListener(callback: (String?) -> Unit) {
        handler.post { listener = callback }
    }

    fun setPolicyEnabled(enabled: Boolean) {
        handler.post {
            if (enabled == policyRequested) {
                if (enabled && retries == MAX_RETRIES) restart()
                return@post
            }
            policyRequested = enabled
            if (enabled) {
                NetworkObserver.addListener(physicalListener)
                NetworkObserver.start()
                restart()
            } else {
                NetworkObserver.removeListener(physicalListener)
                trackHandover(null)
                stopIfIdle()
                if (lastReport is Reading.Wifi) listener?.invoke(null)
                lastReport = null
            }
        }
    }

    fun refreshCallback() {
        handler.post {
            if (!policyRequested && pendingLookups.isEmpty()) return@post
            unregister()
            restart()
        }
    }

    fun lookupSsid(timeoutMillis: Long, onResult: (String?) -> Unit) {
        handler.post {
            if (pendingLookups.isEmpty()) handler.postDelayed(lookupTimeout, timeoutMillis)
            pendingLookups.add(onResult)
            restart()
        }
    }

    private fun networkChanged() {
        val previous = lastReport as? Reading.Wifi
        val physical = NetworkObserver.physical?.network
        if (policyRequested && previous != null && physical != null) {
            trackHandover(physical.takeUnless { it == previous.network }, DEBOUNCE_MILLIS)
        }
        if (policyRequested || pendingLookups.isNotEmpty()) restart(DEBOUNCE_MILLIS)
    }

    private fun restart(delay: Long = 0L) {
        retries = 0
        handler.removeCallbacks(evaluateRunnable)
        handler.postDelayed(evaluateRunnable, delay)
    }

    private fun evaluate(timedOut: Boolean = false) {
        if (!policyRequested && pendingLookups.isEmpty()) return
        val allowed = query("location permission") {
            ContextCompat.checkSelfPermission(
                GlobalState.application,
                Manifest.permission.ACCESS_FINE_LOCATION,
            ) == PackageManager.PERMISSION_GRANTED
        }
        if (allowed == false) unregister()
        if (!timedOut && allowed == true && needsCallback()) register()

        val reading = query("current Wi-Fi") { readNetwork(allowed == true) } ?: Reading.Unavailable
        val wifi = reading as? Reading.Wifi
        val previous = lastReport as? Reading.Wifi
        val unresolved = reading != Reading.OutsideWifi && wifi?.ssid == null
        if (!timedOut && policyRequested && reading != Reading.Unavailable) {
            val replacement = wifi?.network?.takeIf { unresolved && previous != null && it != previous.network }
            trackHandover(replacement)
            when {
                !unresolved -> publish(reading)
                replacement != null && (allowed == false || handoverExpired) -> {
                    trackHandover(null)
                    publish(Reading.OutsideWifi)
                }
            }
        }
        if (pendingLookups.isNotEmpty() && (timedOut || !unresolved || allowed == false)) {
            val network = wifi?.network ?: NetworkObserver.physical?.network
            val fallback = previous?.takeIf { unresolved && allowed == true && it.network == network }
            completeLookups(wifi?.ssid ?: fallback?.ssid)
        }
        if (!policyRequested && pendingLookups.isEmpty()) {
            stopIfIdle()
            return
        }
        if (!timedOut && allowed != false && (unresolved || needsCallback()) && retries < MAX_RETRIES) {
            handler.removeCallbacks(evaluateRunnable)
            handler.postDelayed(evaluateRunnable, DEBOUNCE_MILLIS shl retries++)
        }
    }

    private fun trackHandover(network: Network?, debounce: Long = 0L) {
        if (handoverNetwork == network) return
        handler.removeCallbacks(handoverTimeout)
        handoverNetwork = network
        handoverExpired = false
        if (network != null) handler.postDelayed(handoverTimeout, debounce + HANDOVER_MILLIS)
    }

    private fun publish(reading: Reading) {
        if (lastReport == reading) return
        lastReport = reading
        listener?.invoke((reading as? Reading.Wifi)?.ssid)
    }

    private fun completeLookups(ssid: String?) {
        handler.removeCallbacks(lookupTimeout)
        val waiters = pendingLookups.toList()
        pendingLookups.clear()
        waiters.forEach { it(ssid) }
    }

    private fun stopIfIdle() {
        if (policyRequested || pendingLookups.isNotEmpty()) return
        handler.removeCallbacks(evaluateRunnable)
        unregister()
    }

    @Suppress("DEPRECATION", "MissingPermission")
    private fun readNetwork(allowed: Boolean): Reading {
        val cm = connectivity ?: return Reading.Unavailable
        val physical = NetworkObserver.physical?.network
        if (physical == null && NetworkObserver.disconnected) return Reading.OutsideWifi
        val network = physical ?: cm.activeNetwork ?: return Reading.OutsideWifi
        val caps = cm.getNetworkCapabilities(network) ?: return Reading.Unavailable
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return Reading.Unavailable
        if (!caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
            !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
        ) return Reading.OutsideWifi
        val ssid = when {
            !allowed -> null
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.S -> ssids[network]
            else -> query("connection info") {
                normalizeSsid(GlobalState.application.getSystemService<WifiManager>()?.connectionInfo?.ssid)
            }
        }
        return Reading.Wifi(network, ssid)
    }

    private fun normalizeSsid(ssid: String?): String? = ssid?.removeSurrounding("\"")?.takeIf {
        it.isNotEmpty() && it != WifiManager.UNKNOWN_SSID && it != "0x"
    }

    private fun needsCallback() = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && wifiCallback == null

    private fun register() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return
        wifiCallback = query("register Wi-Fi callback") {
            val callback = object : ConnectivityManager.NetworkCallback(
                ConnectivityManager.NetworkCallback.FLAG_INCLUDE_LOCATION_INFO,
            ) {
                override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
                    if (this !== wifiCallback) return
                    val ssid = query("SSID") { normalizeSsid((capabilities.transportInfo as? WifiInfo)?.ssid) }
                    if (ssid == null) ssids.remove(network) else ssids[network] = ssid
                    networkChanged()
                }

                override fun onLost(network: Network) {
                    if (this !== wifiCallback) return
                    ssids.remove(network)
                    networkChanged()
                }
            }
            val request = NetworkRequest.Builder()
                .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                .build()
            requireNotNull(connectivity).registerNetworkCallback(request, callback, handler)
            callback
        }
    }

    private fun unregister() {
        val callback = wifiCallback ?: return
        wifiCallback = null
        ssids.clear()
        query("unregister Wi-Fi callback") { connectivity?.unregisterNetworkCallback(callback) }
    }

    private inline fun <T> query(operation: String, read: () -> T): T? = try {
        read()
    } catch (error: Exception) {
        Log.w("FlClash", "Unable to query $operation: ${error.javaClass.simpleName}")
        null
    }
}
