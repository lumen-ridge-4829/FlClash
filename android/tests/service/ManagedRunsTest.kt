package com.follow.clash.service

import com.follow.clash.common.AccessControlMode
import com.follow.clash.common.RunId
import com.follow.clash.service.models.AccessControlProps
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.runTest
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

    override fun openTunnel(options: VpnOptions): Tunnel? {
        if (!options.enable) return null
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

private fun ManagedRuns.startBlocking(id: RunId, options: VpnOptions, admitted: () -> Boolean) =
    runBlocking { start(id, options, admitted) }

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
        val start = callers.submit<Result<Unit>> { runCatching { runs.startBlocking(first, options) { true } } }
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
        worker.submit {}.get(2, TimeUnit.SECONDS)
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), resources.events)
    }

    @Test
    fun `withdrawing a queued start never opens a tunnel and leaves cleanup running`() {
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
            resources.events += "closed"
        }
        previous.startBlocking(first, options) { true }
        assertEquals(first, callers.submit<RunId?> { previous.end() }.get(2, TimeUnit.SECONDS))
        assertTrue(stopping.await(5, TimeUnit.SECONDS))

        val replacement = Resources().apply {
            duringOpen = { events += "open" }
        }
        val next = ManagedRuns(replacement, queue)
        val start = callers.submit<Result<Unit>> { runCatching { next.startBlocking(second, options) { true } } }
        try {
            assertTrue(submitted.await(5, TimeUnit.SECONDS))
            assertEquals(second, next.end())
            assertTrue(start.get(1, TimeUnit.SECONDS).isFailure)
            assertFalse(resources.events.contains("closed"))
            assertEquals(listOf("modules up", "modules down"), replacement.events)
        } finally {
            release.countDown()
        }
        worker.submit {}.get(2, TimeUnit.SECONDS)
        assertEquals("closed", resources.events.last())
        assertEquals(listOf("modules up", "modules down"), replacement.events)
    }

    @Test
    fun `an explicit stop racing a revoke observes its cleanup before returning`() {
        val revoking = CountDownLatch(1)
        val stopping = CountDownLatch(1)
        resources.duringStopModules = {
            revoking.countDown()
            check(stopping.await(5, TimeUnit.SECONDS))
        }
        runs.startBlocking(first, options) { true }
        val revoked = callers.submit<RunId?> { runs.end() }
        assertTrue(revoking.await(5, TimeUnit.SECONDS))
        assertFalse(runs.holds(first))
        val stopped = callers.submit<List<String>> {
            stopping.countDown()
            assertNull(runs.end())
            runBlocking { tunnels.stopListener {} }
            resources.events.toList()
        }
        assertEquals(first, revoked.get(5, TimeUnit.SECONDS))
        assertEquals(
            listOf("modules up", "attach", "modules down", "detach"),
            stopped.get(5, TimeUnit.SECONDS),
        )
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun `a caller can leave a slow stop without letting the next descriptor overtake cleanup`() = runTest {
        val stopping = CountDownLatch(1)
        val release = CountDownLatch(1)
        val submitted = CountDownLatch(4)
        val queue = TunnelQueue { task ->
            worker.execute(task)
            submitted.countDown()
        }
        val previous = ManagedRuns(resources, queue)
        resources.duringDetach = {
            stopping.countDown()
            check(release.await(10, TimeUnit.SECONDS))
            resources.events += "closed"
        }
        previous.startBlocking(first, options) { true }
        val ended = callers.submit<RunId?> { previous.end() }
        try {
            assertEquals(first, ended.get(1, TimeUnit.SECONDS))
            assertTrue(stopping.await(1, TimeUnit.SECONDS))
            assertFalse(previous.holds(first))
            queue.stopListener { resources.events += "listeners closed" }
            assertEquals(2_000L, testScheduler.currentTime)
            val replacement = Resources().apply {
                duringOpen = { resources.events += "establish" }
                duringAttach = { resources.events += "new descriptor" }
            }
            val next = ManagedRuns(replacement, queue)
            val start = callers.submit { next.startBlocking(second, options) { true } }
            assertTrue(submitted.await(1, TimeUnit.SECONDS))
            assertFalse(start.isDone)
            assertFalse(resources.events.contains("establish"))
            assertEquals(listOf("modules up"), replacement.events)
            release.countDown()
            start.get(2, TimeUnit.SECONDS)
            assertEquals(
                listOf("closed", "listeners closed", "establish", "new descriptor"),
                resources.events.takeLast(4),
            )
            assertTrue(next.holds(second))
            next.end()
        } finally {
            release.countDown()
        }
    }

    @Test
    @OptIn(ExperimentalCoroutinesApi::class)
    fun `cancelled resume does not wait out a second receipt or cancel the old stop`() = runTest {
        val stopping = CountDownLatch(1)
        val release = CountDownLatch(1)
        resources.duringDetach = {
            stopping.countDown()
            check(release.await(5, TimeUnit.SECONDS))
            resources.events += "closed"
        }
        runs.startBlocking(first, options) { true }
        runs.end()
        try {
            assertTrue(stopping.await(1, TimeUnit.SECONDS))
            tunnels.stopListener { resources.events += "listeners closed" }
            assertEquals(2_000L, testScheduler.currentTime)
            val nextResources = Resources().apply { duringOpen = { events += "establish" } }
            val next = ManagedRuns(nextResources, tunnels)
            val resume = launch(start = CoroutineStart.UNDISPATCHED) { next.start(second, options) { true } }
            assertTrue(resume.isActive)
            resume.cancelAndJoin()
            tunnels.stopListener { resources.events += "duplicate stop" }
            assertEquals(2_000L, testScheduler.currentTime)
            assertFalse(next.holds(second))
            assertFalse(resources.events.contains("closed"))
            release.countDown()
            worker.submit {}.get(2, TimeUnit.SECONDS)
            assertEquals(listOf("closed", "listeners closed"), resources.events.takeLast(2))
            assertEquals(listOf("modules up", "modules down"), nextResources.events)
        } finally {
            release.countDown()
        }
    }

    @Test
    fun `a proxy run waits for the previous VPN to release its listeners`() {
        val stopping = CountDownLatch(1)
        val release = CountDownLatch(1)
        val submitted = CountDownLatch(3)
        val queue = TunnelQueue { task ->
            worker.execute(task)
            submitted.countDown()
        }
        val previous = ManagedRuns(resources, queue)
        resources.duringDetach = {
            stopping.countDown()
            check(release.await(5, TimeUnit.SECONDS))
        }
        previous.startBlocking(first, options) { true }
        previous.end()
        val proxy = ManagedRuns(Resources(), queue)
        try {
            assertTrue(stopping.await(2, TimeUnit.SECONDS))
            val start = callers.submit { proxy.startBlocking(second, options.copy(enable = false)) { true } }
            assertTrue(submitted.await(2, TimeUnit.SECONDS))
            assertFalse(start.isDone)
            release.countDown()
            start.get(2, TimeUnit.SECONDS)
            assertTrue(proxy.holds(second))
            proxy.end()
        } finally {
            release.countDown()
        }
    }

    @Test
    fun `a late cleanup from another service cannot detach the new owner`() {
        val replacement = Resources()
        val next = ManagedRuns(replacement, tunnels)
        runs.startBlocking(first, options) { true }
        next.startBlocking(second, options) { true }

        assertEquals(first, runs.end())
        worker.submit {}.get(2, TimeUnit.SECONDS)
        assertTrue(next.holds(second))
        assertEquals(listOf("modules up", "attach"), replacement.events)
        assertEquals(listOf("modules up", "attach", "detach", "modules down"), resources.events)

        assertEquals(second, next.end())
        worker.submit {}.get(2, TimeUnit.SECONDS)
        assertEquals(listOf("modules up", "attach", "modules down", "detach"), replacement.events)
    }
}

class ManagedRunsTest {
    private val resources = Resources()
    private val runs = ManagedRuns(resources)

    private fun start(serial: Long, admitted: () -> Boolean = { true }) =
        runs.startBlocking(RunId(1, serial), options, admitted)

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
    fun `a run no longer wanted never opens a tunnel`() {
        resources.duringOpen = { throw AssertionError("unexpected establish") }
        val error = runCatching { start(1) { false } }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "modules down"), resources.events)
    }

    @Test
    fun `a run ended while its tunnel opens discards it whatever the caller wants`() {
        resources.duringOpen = { runs.end() }

        val error = runCatching { start(1) }.exceptionOrNull()

        assertTrue(error is IllegalStateException)
        assertEquals(listOf("modules up", "modules down", "discard"), resources.events)
    }
}
