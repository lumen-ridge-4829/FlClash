package com.follow.clash.packages

import com.follow.clash.models.InstalledPackage
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class PackageScanCacheTest {
    @Test
    fun `concurrent readers share the scan and its cached snapshot`() = runBlocking {
        val scan = BlockingScan()
        val calls = AtomicInteger()
        val snapshot = packages("Installed app")
        val cache = PackageScanCache {
            if (calls.incrementAndGet() == 1) scan.block()
            snapshot
        }
        val first = async(Dispatchers.IO) { cache.get() }
        try {
            scan.awaitStarted()
            val second = async(start = CoroutineStart.UNDISPATCHED) { cache.get() }
            assertFalse(second.isCompleted)
            assertEquals(1, calls.get())
            scan.release()
            assertEquals(snapshot, first.await())
            assertEquals(snapshot, second.await())
            assertEquals(snapshot, cache.get())
            assertEquals(1, calls.get())
        } finally {
            scan.release()
        }
    }

    @Test
    fun `invalidation returns during a blocked scan and newer readers get a fresh snapshot`() = runBlocking {
        val scan = BlockingScan()
        val calls = AtomicInteger()
        val stale = packages("Previous label")
        val fresh = packages("Updated label")
        val cache = PackageScanCache {
            if (calls.incrementAndGet() == 1) {
                scan.block()
                stale
            } else {
                fresh
            }
        }
        val oldReader = async(Dispatchers.IO) { cache.get() }
        try {
            scan.awaitStarted()
            val invalidate = async(Dispatchers.Default) { cache.invalidate() }
            withTimeout(5_000) { invalidate.await() }
            assertFalse(oldReader.isCompleted)

            val newReader = async(Dispatchers.IO) { cache.get() }
            assertEquals(fresh, withTimeout(5_000) { newReader.await() })
            assertFalse(oldReader.isCompleted)

            scan.release()
            assertEquals(fresh, oldReader.await())
            assertEquals(fresh, cache.get())
            assertEquals(2, calls.get())
        } finally {
            scan.release()
        }
    }

    @Test
    fun `a failed scan can be retried in the same version`() = runBlocking {
        val snapshot = packages("Installed app")
        var calls = 0
        val cache = PackageScanCache {
            check(++calls > 1) { "Package manager unavailable" }
            snapshot
        }

        val error = runCatching { cache.get() }.exceptionOrNull()
        assertEquals("Package manager unavailable", error?.message)
        assertEquals(snapshot, cache.get())
        assertEquals(2, calls)
    }

    private fun packages(label: String): List<InstalledPackage> = listOf(
        InstalledPackage(
            packageName = "com.example.app",
            label = label,
            system = false,
            internet = true,
            lastUpdateTime = 0,
        ),
    )

    private class BlockingScan {
        private val started = CountDownLatch(1)
        private val released = CountDownLatch(1)

        fun block() {
            started.countDown()
            check(released.await(15, TimeUnit.SECONDS)) { "Scan was not released" }
        }

        fun awaitStarted() {
            assertTrue("Scan did not start", started.await(5, TimeUnit.SECONDS))
        }

        fun release() = released.countDown()
    }
}
