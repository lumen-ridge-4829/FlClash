package com.follow.clash.service

import com.follow.clash.common.GlobalState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

class ForegroundNotificationTest {
    private val events = mutableListOf<String>()
    private val logs = mutableListOf<String>()
    private var time = 0L
    private var onPromote: () -> Unit = {}
    private var onNotify: () -> Unit = {}

    private fun notification(id: Int) = ForegroundNotification<String, String>(
        id = id,
        promote = { service, number, text ->
            onPromote()
            events += "promote $service $number $text"
        },
        notify = { service, number, text ->
            onNotify()
            events += "notify $service $number $text"
        },
        remove = { events += "remove $it" },
        now = { time },
        log = { logs += it },
    )

    @Test
    fun `both services promote once then refresh the same notification until stopped`() {
        for (id in listOf(GlobalState.NOTIFICATION_ID, GlobalState.STANDBY_NOTIFICATION_ID)) {
            events.clear()
            val run = notification(id).start("service") { "initial" }
            run.update { "changed" }
            run.update { "unlocked" }
            run.close()
            run.update { throw AssertionError("built after stop") }
            run.close()

            assertEquals(
                listOf(
                    "promote service $id initial",
                    "notify service $id changed",
                    "notify service $id unlocked",
                    "remove service",
                ),
                events,
            )
        }
    }

    @Test
    fun `the caller sees a failed promotion immediately`() {
        val failure = IllegalStateException("rejected")
        onPromote = { throw failure }
        val error = assertThrows(IllegalStateException::class.java) {
            notification(1).start("vpn") { "initial" }
        }
        assertSame(failure, error)
        assertTrue(logs.isEmpty())
    }

    @Test
    fun `a replaced service cannot overwrite or remove the new run`() {
        val foreground = notification(1)
        val previous = foreground.start("vpn") { "initial" }
        val current = foreground.start("proxy") { "initial" }
        previous.update { "stale" }
        previous.close()
        current.update { "speed" }
        current.close()
        assertEquals(
            listOf("promote vpn 1 initial", "promote proxy 1 initial", "notify proxy 1 speed", "remove proxy"),
            events,
        )
    }

    @Test
    fun `a stop racing an in-flight publication removes the notification last`() {
        val sending = CountDownLatch(1)
        val stopping = CountDownLatch(1)
        val worker = Executors.newSingleThreadExecutor()
        val run = notification(1).start("vpn") { "initial" }
        onNotify = {
            sending.countDown()
            assertTrue(stopping.await(5, TimeUnit.SECONDS))
        }
        try {
            val stopped = worker.submit {
                assertTrue(sending.await(5, TimeUnit.SECONDS))
                stopping.countDown()
                run.close()
            }
            run.update { "speed" }
            stopped.get(5, TimeUnit.SECONDS)
            run.update { "too late" }
            assertEquals(listOf("promote vpn 1 initial", "notify vpn 1 speed", "remove vpn"), events)
        } finally {
            worker.shutdownNow()
        }
    }

    @Test
    fun `update failures are rate limited without suppressing the next refresh`() {
        val run = notification(2).start("standby") { "initial" }
        onNotify = { throw SecurityException("private data") }
        repeat(5) { run.update { "title" } }
        time = 59_999L
        run.update { throw IllegalArgumentException("private data") }
        assertEquals(1, logs.size)
        time++
        run.update { "title" }
        assertEquals(2, logs.size)
        assertTrue(logs.none { "private data" in it })
        onNotify = {}
        run.update { "recovered" }
        assertEquals("notify standby 2 recovered", events.last())
    }

    @Test
    fun `a screen subscription failure uses the same log budget and cancellation escapes`() = runBlocking {
        val run = notification(1).start("vpn") { "initial" }
        run.observe { throw SecurityException() }
        run.update { throw IllegalStateException() }
        assertEquals(1, logs.size)
        val failure = runCatching { run.observe { throw CancellationException() } }
        assertTrue(failure.exceptionOrNull() is CancellationException)
    }

    @Test
    fun `cancellation and fatal errors are never notification failures`() {
        val run = notification(1).start("vpn") { "initial" }
        onNotify = { throw CancellationException() }
        assertThrows(CancellationException::class.java) { run.update { "speed" } }
        assertThrows(AssertionError::class.java) { run.update { throw AssertionError() } }
        assertTrue(logs.isEmpty())
    }
}
