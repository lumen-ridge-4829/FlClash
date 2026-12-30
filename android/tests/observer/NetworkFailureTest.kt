package com.follow.clash.service

import android.net.Network.MOBILE
import android.net.Network.WIFI
import android.net.NetworkCapabilities
import android.os.Looper
import com.follow.clash.core.mobile.Mobile
import com.follow.clash.plugins.DefaultNetworkWatcher
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class NetworkFailureTest : NetworkReplay() {
    @After
    fun restorePlatform() {
        connectivity.beforeCall = {}
    }

    @Test
    fun `failed link query preserves dns until properties arrive and resets only once`() {
        var queries = 0
        connectivity.beforeCall = {
            if (it == "getLinkProperties") {
                queries++
                throw SecurityException()
            }
        }
        connectivity.primary.onAvailable(MOBILE)
        Looper.advanceBy(10_000)
        assertEquals(4, queries)
        assertTrue(Mobile.updates.isEmpty())
        assertEquals(MOBILE, NetworkObserver.physical?.network)
        connectivity.primary.onLinkPropertiesChanged(MOBILE, properties(mobileDns))
        Looper.advanceBy(200)
        assertEquals("$mobileDns:53", Mobile.updates.single().params["dnsServers"].asJsonArray.single().asString)
        expectResets(1)
    }

    @Test
    fun `failed initial reads keep the callback usable without reporting a false disconnect`() {
        for (operation in listOf("activeNetwork", "getNetworkCapabilities", "getLinkProperties")) {
            var failures = 0
            connectivity.beforeCall = {
                if (it == operation) {
                    failures++
                    throw IllegalStateException()
                }
            }
            val updates = mutableListOf<Map<String, Boolean>>()
            val observer = DefaultNetworkWatcher(connectivity, updates::add)
            observer.start()
            assertEquals(0, failures)
            Looper.advanceBy(0)
            assertEquals(1, failures)
            if (operation != "getLinkProperties") assertTrue(updates.isEmpty())
            val callback = requireNotNull(connectivity.latestDefault)
            callback.onCapabilitiesChanged(WIFI, NetworkCapabilities(WIFI.transport))
            Looper.advanceBy(500)
            assertEquals(mapOf("wifi" to true, "vpn" to false), updates.last())
            val count = updates.size
            observer.stop()
            callback.onLost(WIFI)
            Looper.advanceBy(1_000)
            assertEquals(count, updates.size)
        }
    }

    @Test
    fun `a failed default subscription retries and stop cancels its outstanding work`() {
        var attempts = 0
        connectivity.beforeCall = {
            if (it == "registerDefaultNetworkCallback") {
                attempts++
                throw IllegalStateException()
            }
        }
        val observer = DefaultNetworkWatcher(connectivity) {}
        observer.start()
        Looper.advanceBy(500)
        assertEquals(2, attempts)
        observer.stop()
        Looper.advanceBy(10_000)
        assertEquals(2, attempts)
    }
}
