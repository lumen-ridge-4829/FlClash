package com.follow.clash.service

import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.RunId
import com.follow.clash.service.models.AccessControlProps
import com.follow.clash.service.models.VpnOptions
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

private val options = VpnOptions(
    enable = true,
    port = 7890,
    ipv6 = false,
    dnsHijacking = false,
    accessControlProps = AccessControlProps(
        enable = false,
        mode = AccessControlMode.ACCEPT_SELECTED,
        acceptList = emptyList(),
        rejectList = emptyList(),
    ),
    allowBypass = false,
    systemProxy = true,
    bypassDomain = emptyList(),
    routeAddress = emptyList(),
)

private class Resources : RunResources {
    val events = CopyOnWriteArrayList<String>()
    var failAttach = false
    var duringStopModules: () -> Unit = {}
    var duringOpen: () -> Unit = {}
    var duringAttach: () -> Unit = {}
    var duringDetach: () -> Unit = {}

    override fun startModules() {
        events += "modules up"
    }

    override fun stopModules() {
        events += "modules down"
        duringStopModules()
    }

    override fun openTunnel(options: VpnOptions): Tunnel {
        duringOpen()
        return object : Tunnel {
            override fun attach() {
                events += "attach"
                duringAttach()
                check(!failAttach) { "the core is not running" }
            }

            override fun discard() {
                events += "discard"
            }

            override fun detach() {
                events += "detach"
                duringDetach()
            }
        }
    }
}

class TunnelQueueTest {
    private val worker = Executors.newSingleThreadExecutor()
    private val callers = Executors.newCachedThreadPool()
    private val tunnels = TunnelQueue(worker)
    private val resources = Resources()
    private val runs = ManagedRuns(resources, tunnels)
    private val first = RunId(1, 1)
    private val second = RunId(1, 2)

    @After
    fun close() {
        callers.shutdownNow()
        worker.shutdownNow()
    }

    @Test
    fun `ending a blocked attach revokes ownership immediately and detaches only after the handoff`() {
        val attaching = CountDownLatch(1)
        val release = CountDownLatch(1)
        resources.duringAttach = {
            attaching.countDown()
            check(release.await(5, TimeUnit.SECONDS))
        }
        val start = callers.submit<Result<Unit>> { runCatching { runs.start(first, options) { true } } }
        assertTrue(attaching.await(5, TimeUnit.SECONDS))

        try {
            assertEquals(first, callers.submit<RunId?> { runs.end() }.get(2, TimeUnit.SECONDS))
            assertFalse(runs.holds(first))
            assertNull(runs.end())
            assertEquals(listOf("modules up", "attach", "modules down"), resources.events)
        } finally {
            release.countDown()
        }
        assertTrue(start.get(5, TimeUnit.SECONDS).exceptionOrNull() is IllegalStateException)
        tunnels.awaitCleanup()
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), resources.events)
    }

    @Test
    fun `a replacement service waits for the previous cleanup and rechecks permission before attaching`() {
        val submitted = CountDownLatch(3)
        val queue = TunnelQueue { task ->
            worker.execute(task)
            submitted.countDown()
        }
        val previous = ManagedRuns(resources, queue)
        val stopping = CountDownLatch(1)
        val release = CountDownLatch(1)
        resources.duringDetach = {
            stopping.countDown()
            release.await()
        }
        previous.start(first, options) { true }
        assertEquals(first, callers.submit<RunId?> { previous.end() }.get(2, TimeUnit.SECONDS))
        assertTrue(stopping.await(5, TimeUnit.SECONDS))

        val replacement = Resources()
        val next = ManagedRuns(replacement, queue)
        val start = callers.submit<Result<Unit>> { runCatching { next.start(second, options) { true } } }
        try {
            assertTrue(submitted.await(5, TimeUnit.SECONDS))
            assertEquals(second, next.end())
            assertEquals(listOf("modules up", "modules down"), replacement.events)
        } finally {
            release.countDown()
        }
        assertTrue(start.get(5, TimeUnit.SECONDS).exceptionOrNull() is IllegalStateException)
        queue.awaitCleanup()
        assertEquals(listOf("modules up", "modules down", "discard"), replacement.events)
    }

    @Test
    fun `an explicit stop racing a revoke observes its cleanup before returning`() {
        val revoking = CountDownLatch(1)
        val stopping = CountDownLatch(1)
        resources.duringStopModules = {
            revoking.countDown()
            check(stopping.await(5, TimeUnit.SECONDS))
        }
        runs.start(first, options) { true }
        val revoked = callers.submit<RunId?> { runs.end() }
        assertTrue(revoking.await(5, TimeUnit.SECONDS))
        assertFalse(runs.holds(first))
        val stopped = callers.submit<List<String>> {
            stopping.countDown()
            assertNull(runs.end())
            tunnels.awaitCleanup()
            resources.events.toList()
        }
        assertEquals(first, revoked.get(5, TimeUnit.SECONDS))
        assertEquals(
            listOf("modules up", "attach", "modules down", "detach"),
            stopped.get(5, TimeUnit.SECONDS),
        )
    }

    @Test
    fun `a late cleanup from another service cannot detach the new owner`() {
        val replacement = Resources()
        val next = ManagedRuns(replacement, tunnels)
        runs.start(first, options) { true }
        next.start(second, options) { true }

        assertEquals(first, runs.end())
        tunnels.awaitCleanup()
        assertTrue(next.holds(second))
        assertEquals(listOf("modules up", "attach"), replacement.events)
        assertEquals(listOf("modules up", "attach", "modules down"), resources.events)

        assertEquals(second, next.end())
        tunnels.awaitCleanup()
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), replacement.events)
    }
}

class ManagedRunsTest {
    private val resources = Resources()
    private val runs = ManagedRuns(resources)

    private fun start(serial: Long, admitted: () -> Boolean = { true }) =
        runs.start(RunId(1, serial), options, admitted)

    @Test
    fun `a Core that fails to take the tunnel still has it detached`() {
        resources.failAttach = true

        val error = runCatching { start(1) }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), resources.events)
        assertNull(runs.end())
    }

    @Test
    fun `an end releases that run once and names it`() {
        start(1)

        assertTrue(runs.holds(RunId(1, 1)))
        assertEquals(RunId(1, 1), runs.end())
        assertFalse(runs.holds(RunId(1, 1)))
        assertNull(runs.end())
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), resources.events)
    }

    @Test
    fun `a new run releases what the previous one still held before taking its own`() {
        start(1)
        start(2)

        assertEquals(
            listOf("modules up", "attach", "modules down", "detach", "modules up", "attach"),
            resources.events,
        )
        assertFalse(runs.holds(RunId(1, 1)))
        assertEquals(RunId(1, 2), runs.end())
    }

    @Test
    fun `a run no longer wanted discards its tunnel and never attaches it`() {
        val error = runCatching { start(1) { false } }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "discard", "modules down"), resources.events)
    }

    @Test
    fun `a run ended while its tunnel opens discards it whatever the caller wants`() {
        resources.duringOpen = { runs.end() }

        val error = runCatching { start(1) }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "modules down", "discard"), resources.events)
    }
}
