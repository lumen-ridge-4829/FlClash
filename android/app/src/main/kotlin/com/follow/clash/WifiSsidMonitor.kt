package com.follow.clash

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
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
import androidx.core.content.ContextCompat
import com.follow.clash.common.GlobalState
import com.follow.clash.service.NetworkObserver
import java.util.concurrent.ConcurrentHashMap

internal object WifiSsidMonitor {
    private const val DEBOUNCE_MILLIS = 500L

    private val lock = Any()
    private val context: Context get() = GlobalState.application
    private val connectivityManager: ConnectivityManager? by lazy {
        context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
    }
    private val wifiManager: WifiManager? by lazy {
        context.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    }
    private val handler by lazy {
        Handler(HandlerThread("WifiSsidMonitor").apply { start() }.looper)
    }

    private val wifiInfoByNetwork = ConcurrentHashMap<Network, WifiInfo>()
    private val pendingLookups = mutableListOf<(String?) -> Unit>()
    private var wifiNetworkCallback: ConnectivityManager.NetworkCallback? = null
    private var policyEnabled = false
    private var physicalWatching = false
    private var listener: ((String?) -> Unit)? = null
    private var lastReportedSsid: String? = null
    private var hasReported = false
    private var lookupTimeout: Runnable? = null

    private val evaluateRunnable = Runnable { evaluatePolicy() }
    private val physicalListener: () -> Unit = { scheduleEvaluate() }

    fun setListener(callback: (String?) -> Unit) {
        synchronized(lock) { listener = callback }
    }

    fun hasForegroundLocation(ctx: Context = context): Boolean =
        ContextCompat.checkSelfPermission(
            ctx,
            Manifest.permission.ACCESS_FINE_LOCATION,
        ) == PackageManager.PERMISSION_GRANTED

    fun hasBackgroundLocation(ctx: Context = context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
            ContextCompat.checkSelfPermission(
                ctx,
                Manifest.permission.ACCESS_BACKGROUND_LOCATION,
            ) == PackageManager.PERMISSION_GRANTED

    fun setPolicyEnabled(enabled: Boolean) {
        var dispatchNull = false
        var callback: ((String?) -> Unit)? = null
        synchronized(lock) {
            if (policyEnabled == enabled) return
            policyEnabled = enabled
            if (enabled) {
                NetworkObserver.start()
                if (!physicalWatching) {
                    NetworkObserver.addListener(physicalListener)
                    physicalWatching = true
                }
                registerWifiCallbackLocked()
                scheduleEvaluateLocked(0L)
            } else {
                if (physicalWatching) {
                    NetworkObserver.removeListener(physicalListener)
                    physicalWatching = false
                }
                handler.removeCallbacks(evaluateRunnable)
                if (pendingLookups.isEmpty()) {
                    unregisterWifiCallbackLocked()
                }
                if (hasReported && lastReportedSsid != null) {
                    lastReportedSsid = null
                    dispatchNull = true
                    callback = listener
                } else {
                    lastReportedSsid = null
                    hasReported = false
                }
            }
        }
        if (dispatchNull) {
            callback?.invoke(null)
        }
    }

    fun refreshCallback() {
        synchronized(lock) {
            if (!policyEnabled && pendingLookups.isEmpty()) {
                unregisterWifiCallbackLocked()
                return
            }
            unregisterWifiCallbackLocked()
            registerWifiCallbackLocked()
            if (policyEnabled) {
                scheduleEvaluateLocked(0L)
            }
        }
    }

    fun lookupSsid(timeoutMillis: Long, onResult: (String?) -> Unit) {
        if (!hasForegroundLocation()) {
            onResult(null)
            return
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            onResult(legacyWifiSsid())
            return
        }
        if (connectivityManager == null) {
            onResult(null)
            return
        }
        currentSsid()?.let { ssid ->
            onResult(ssid)
            return
        }
        val shouldFailImmediately = synchronized(lock) {
            pendingLookups.add(onResult)
            val ok = registerWifiCallbackLocked()
            if (!ok) {
                pendingLookups.remove(onResult)
                false
            } else {
                scheduleLookupTimeoutLocked(timeoutMillis)
                true
            }
        }
        if (!shouldFailImmediately) {
            onResult(null)
        }
    }

    fun currentSsid(): String? {
        if (!hasForegroundLocation()) return null
        val cm = connectivityManager ?: return null
        val physicalNetwork = NetworkObserver.physical?.network
        if (physicalNetwork != null) {
            val caps = runCatching { cm.getNetworkCapabilities(physicalNetwork) }.getOrNull()
            if (caps != null &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) &&
                !caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
            ) {
                return null
            }
        }
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) {
            return legacyWifiSsid()
        }
        val activeNetwork = cm.activeNetwork
        val info = physicalNetwork?.let(wifiInfoByNetwork::get)
            ?: activeNetwork?.let(wifiInfoByNetwork::get)
            ?: wifiInfoByNetwork.values.firstOrNull()
        return normalizeSsid(info?.ssid)
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun legacyWifiSsid(): String? = normalizeSsid(wifiManager?.connectionInfo?.ssid)

    private fun normalizeSsid(ssid: String?): String? {
        val normalized = ssid?.removeSurrounding("\"")
        return normalized?.takeIf {
            it.isNotEmpty() && it != WifiManager.UNKNOWN_SSID && it != "0x"
        }
    }

    private fun registerWifiCallbackLocked(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.S) return false
        if (!hasForegroundLocation()) {
            unregisterWifiCallbackLocked()
            return false
        }
        if (wifiNetworkCallback != null) return true
        val cm = connectivityManager ?: return false
        val callback = object : ConnectivityManager.NetworkCallback(FLAG_INCLUDE_LOCATION_INFO) {
            override fun onCapabilitiesChanged(
                network: Network,
                capabilities: NetworkCapabilities,
            ) {
                val wifiInfo = capabilities.transportInfo as? WifiInfo
                if (wifiInfo == null) {
                    wifiInfoByNetwork.remove(network)
                } else {
                    wifiInfoByNetwork[network] = wifiInfo
                }
                val resolved = currentSsid()
                val waiters = if (resolved != null) takePendingLookups() else emptyList()
                waiters.forEach { it(resolved) }
                synchronized(lock) {
                    if (policyEnabled) {
                        scheduleEvaluateLocked(DEBOUNCE_MILLIS)
                    } else if (pendingLookups.isEmpty()) {
                        unregisterWifiCallbackLocked()
                    }
                }
            }

            override fun onLost(network: Network) {
                wifiInfoByNetwork.remove(network)
                synchronized(lock) {
                    if (policyEnabled) {
                        scheduleEvaluateLocked(DEBOUNCE_MILLIS)
                    }
                }
            }
        }
        val request = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
            .build()
        return runCatching { cm.registerNetworkCallback(request, callback, handler) }
            .onSuccess { wifiNetworkCallback = callback }
            .isSuccess
    }

    private fun unregisterWifiCallbackLocked() {
        val callback = wifiNetworkCallback ?: return
        wifiNetworkCallback = null
        wifiInfoByNetwork.clear()
        connectivityManager?.let { cm ->
            runCatching { cm.unregisterNetworkCallback(callback) }
        }
    }

    private fun scheduleLookupTimeoutLocked(timeoutMillis: Long) {
        if (lookupTimeout != null) return
        val timeout = Runnable {
            val ssid = currentSsid()
            val waiters = takePendingLookups()
            waiters.forEach { it(ssid) }
            synchronized(lock) {
                if (!policyEnabled && pendingLookups.isEmpty()) {
                    unregisterWifiCallbackLocked()
                }
            }
        }
        lookupTimeout = timeout
        handler.postDelayed(timeout, timeoutMillis)
    }

    private fun takePendingLookups(): List<(String?) -> Unit> = synchronized(lock) {
        lookupTimeout?.let {
            handler.removeCallbacks(it)
            lookupTimeout = null
        }
        if (pendingLookups.isEmpty()) return emptyList()
        pendingLookups.toList().also { pendingLookups.clear() }
    }

    private fun scheduleEvaluate() {
        synchronized(lock) {
            if (policyEnabled) {
                scheduleEvaluateLocked(DEBOUNCE_MILLIS)
            }
        }
    }

    private fun scheduleEvaluateLocked(delayMillis: Long) {
        handler.removeCallbacks(evaluateRunnable)
        handler.postDelayed(evaluateRunnable, delayMillis)
    }

    private fun evaluatePolicy() {
        val callback: ((String?) -> Unit)?
        val next: String?
        synchronized(lock) {
            if (!policyEnabled) return
            next = currentSsid()
            if (hasReported && lastReportedSsid == next) return
            hasReported = true
            lastReportedSsid = next
            callback = listener
        }
        callback?.invoke(next)
    }
}
