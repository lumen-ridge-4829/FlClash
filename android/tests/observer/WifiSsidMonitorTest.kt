package com.follow.clash

import android.net.ConnectivityManager.NetworkCallback
import android.net.Network
import android.net.Network.OTHER_WIFI
import android.net.Network.WIFI
import android.net.NetworkCapabilities
import android.net.wifi.WifiInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Looper
import com.follow.clash.service.NetworkReplay
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class WifiSsidMonitorTest : NetworkReplay() {
    private val modern = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
    private val changes = mutableListOf<String?>()

    @Before
    fun attach() {
        WifiSsidMonitor.setListener(changes::add)
    }

    @After
    fun stopPolicy() {
        connectivity.beforeCall = {}
        connectivity.locationGranted = true
        connectivity.wifi.connectionInfo = null
        WifiSsidMonitor.setPolicyEnabled(false)
        Looper.advanceBy(10_000)
        assertNull(connectivity.wifiCallback)
    }

    private fun reportSsid(
        ssid: String?,
        network: Network = WIFI,
        source: NetworkCallback? = connectivity.wifiCallback,
    ) {
        val info = WifiInfo(ssid)
        if (modern) {
            val capabilities = NetworkCapabilities(network.transport).apply { transportInfo = info }
            requireNotNull(source).onCapabilitiesChanged(network, capabilities)
        } else {
            connectivity.wifi.connectionInfo = info
            WifiSsidMonitor.refreshCallback()
        }
    }

    private fun excludeOffice() {
        WifiSsidMonitor.setPolicyEnabled(true)
        Looper.advanceBy(0)
        reportSsid("\"Office\"")
        Looper.advanceBy(500)
        assertEquals(listOf("Office"), changes)
    }

    @Test
    fun `unknown name on the same wifi never publishes a departure even after lookup timeout`() {
        excludeOffice()
        reportSsid(WifiManager.UNKNOWN_SSID)
        val results = mutableListOf<String?>()
        WifiSsidMonitor.lookupSsid(3_000, results::add)
        Looper.advanceBy(10_000)
        assertEquals(listOf("Office"), results)
        reportSsid("Office")
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office"), changes)
        moveToMobile()
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office", null), changes)
    }

    @Test
    fun `wifi handover waits for its own name and ignores the old network`() {
        excludeOffice()
        if (!modern) reportSsid(null)
        connectivity.best.onLinkPropertiesChanged(OTHER_WIFI, properties(wifiDns))
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office"), changes)
        reportSsid("Coffee", OTHER_WIFI)
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office", "Coffee"), changes)
        candidates.onLost(OTHER_WIFI)
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office", "Coffee", null), changes)
    }

    @Test
    fun `a different physical wifi cannot keep the previous exclusion forever`() {
        excludeOffice()
        if (!modern) reportSsid(null)
        connectivity.best.onLinkPropertiesChanged(OTHER_WIFI, properties(wifiDns))
        Looper.advanceBy(10_000)
        assertEquals(listOf("Office", null), changes)
    }

    @Test
    fun `repeated unknown names cannot postpone departure from the excluded wifi`() {
        excludeOffice()
        connectivity.best.onLinkPropertiesChanged(OTHER_WIFI, properties(wifiDns))
        repeat(2) {
            reportSsid(WifiManager.UNKNOWN_SSID, OTHER_WIFI)
            Looper.advanceBy(2_000)
            assertEquals(listOf("Office"), changes)
        }
        reportSsid(WifiManager.UNKNOWN_SSID, OTHER_WIFI)
        Looper.advanceBy(200)
        assertEquals(listOf("Office", null), changes)
        Looper.advanceBy(10_000)
        assertEquals(listOf("Office", null), changes)
    }

    @Test
    fun `signal callbacks faster than debounce cannot hide a physical handover`() {
        excludeOffice()
        connectivity.best.onLinkPropertiesChanged(OTHER_WIFI, properties(wifiDns))
        repeat(42) {
            reportSsid(WifiManager.UNKNOWN_SSID, OTHER_WIFI)
            Looper.advanceBy(100)
        }
        assertEquals(listOf("Office", null), changes)
    }

    @Test
    fun `returning to the same wifi with a hidden name cancels departure`() {
        excludeOffice()
        reportSsid(WifiManager.UNKNOWN_SSID)
        connectivity.best.onLinkPropertiesChanged(OTHER_WIFI, properties(wifiDns))
        Looper.advanceBy(2_000)
        connectivity.best.onLinkPropertiesChanged(WIFI, properties(wifiDns))
        repeat(3) {
            reportSsid(WifiManager.UNKNOWN_SSID)
            Looper.advanceBy(2_000)
            assertEquals(listOf("Office"), changes)
        }
    }

    @Test
    fun `failed platform reads do not resume a paused policy or poison later callbacks`() {
        excludeOffice()
        val operation = if (modern) "getNetworkCapabilities" else "connectionInfo"
        var failures = 0
        connectivity.beforeCall = {
            if (it == operation) {
                failures++
                throw SecurityException()
            }
        }
        reportSsid("Coffee")
        Looper.advanceBy(10_000)
        assertEquals(4, failures)
        assertEquals(listOf("Office"), changes)
        connectivity.beforeCall = {}
        reportSsid("Coffee")
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office", "Coffee"), changes)
    }

    @Test
    fun `one shot reads run asynchronously and unregister after a timeout`() {
        val calls = mutableListOf<String>()
        connectivity.beforeCall = { calls.add(it) }
        val results = mutableListOf<String?>()
        WifiSsidMonitor.lookupSsid(3_000, results::add)
        WifiSsidMonitor.lookupSsid(3_000, results::add)
        assertTrue(calls.isEmpty())
        assertTrue(results.isEmpty())
        Looper.advanceBy(2_999)
        assertTrue(results.isEmpty())
        Looper.advanceBy(1)
        assertEquals(listOf(null, null), results)
        assertNull(connectivity.wifiCallback)
        Looper.advanceBy(5_000)
        assertEquals(2, results.size)
    }

    @Test
    fun `failed registration or permission binder retries are bounded and a fresh sync can recover`() {
        val operation = if (modern) "registerNetworkCallback" else "checkSelfPermission"
        var attempts = 0
        connectivity.beforeCall = {
            if (it == operation) {
                attempts++
                throw IllegalStateException()
            }
        }
        WifiSsidMonitor.setPolicyEnabled(true)
        assertEquals(0, attempts)
        Looper.advanceBy(60_000)
        assertEquals(4, attempts)
        assertNull(connectivity.wifiCallback)
        assertTrue(changes.isEmpty())
        connectivity.beforeCall = {}
        WifiSsidMonitor.setPolicyEnabled(true)
        Looper.advanceBy(0)
        if (modern) assertNotNull(connectivity.wifiCallback)
        reportSsid("Office")
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office"), changes)
    }

    @Test
    fun `a transient failure recovers without another sync or a network change`() {
        val operation = if (modern) "registerNetworkCallback" else "connectionInfo"
        if (!modern) connectivity.wifi.connectionInfo = WifiInfo("Office")
        var attempts = 0
        connectivity.beforeCall = {
            if (it == operation && ++attempts == 1) throw IllegalStateException()
        }
        WifiSsidMonitor.setPolicyEnabled(true)
        Looper.advanceBy(499)
        assertEquals(1, attempts)
        assertTrue(changes.isEmpty())
        Looper.advanceBy(1)
        assertEquals(2, attempts)
        if (modern) reportSsid("Office")
        Looper.advanceBy(10_000)
        assertEquals(listOf("Office"), changes)
        assertEquals(2, attempts)
    }

    @Test
    fun `refresh ignores a retired callback and does not publish its empty cache`() {
        excludeOffice()
        val retired = connectivity.wifiCallback
        if (!modern) connectivity.wifi.connectionInfo = null
        WifiSsidMonitor.refreshCallback()
        Looper.advanceBy(0)
        if (modern) reportSsid("Coffee", source = retired)
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office"), changes)
        reportSsid("Office")
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office"), changes)
    }

    @Test
    fun `location denial does not return the previously readable name`() {
        excludeOffice()
        connectivity.locationGranted = false
        val results = mutableListOf<String?>()
        WifiSsidMonitor.lookupSsid(3_000, results::add)
        Looper.advanceBy(0)
        assertEquals(listOf(null), results)
        assertNull(connectivity.wifiCallback)
        assertEquals(listOf("Office"), changes)
        moveToMobile()
        Looper.advanceBy(1_000)
        assertEquals(listOf("Office", null), changes)
    }
}
