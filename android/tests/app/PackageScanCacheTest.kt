package com.follow.clash.packages

import com.follow.clash.models.InstalledPackage
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class PackageScanCacheTest {
    @Test
    fun `China selection reuses the ordered result without rescanning packages`() = runBlocking {
        val names = listOf("z.app", "other.app", "a.app")
        val cache = PackageScanCache { names.map { app(it) } }
        val scanned = mutableListOf<String>()
        fun matches(name: String): Boolean {
            scanned.add(name)
            return name != "other.app"
        }

        val first = cache.getChinaPackageNames(::matches)
        assertEquals(listOf("z.app", "a.app"), first)
        assertThrows(UnsupportedOperationException::class.java) {
            (first as MutableList<String>).clear()
        }
        assertEquals(first, cache.getChinaPackageNames(::matches))
        assertEquals(names, scanned)
    }

    @Test
    fun `eight China selections share one in-flight scan`() = runBlocking {
        val scan = BlockingScan()
        val scans = AtomicInteger()
        val cache = PackageScanCache { listOf(app("one")) }
        suspend fun select() = cache.getChinaPackageNames {
            if (scans.incrementAndGet() == 1) scan.block()
            true
        }

        val first = async(Dispatchers.IO) { select() }
        try {
            scan.awaitStarted()
            val others = List(7) { async(start = CoroutineStart.UNDISPATCHED) { select() } }
            assertTrue(others.none { it.isCompleted })
            scan.release()
            withTimeout(5_000) {
                for (reader in others + first) assertEquals(listOf("one"), reader.await())
            }
            assertEquals(1, scans.get())
        } finally {
            scan.release()
        }
    }

    @Test
    fun `granting installed apps permission invalidates an empty China selection`() = runBlocking {
        var visible = emptyList<InstalledPackage>()
        val cache = PackageScanCache { visible }
        suspend fun select() = cache.getChinaPackageNames { true }
        assertEquals(emptyList<String>(), select())
        visible = listOf(app("new"))
        cache.invalidate()
        assertEquals(listOf("new"), select())
    }

    @Test
    fun `package replacement during classification cannot restore the old China selection`() = runBlocking {
        val scan = BlockingScan()
        val scans = AtomicInteger()
        var installed = listOf(app("old"))
        val cache = PackageScanCache { installed }
        suspend fun select() = cache.getChinaPackageNames {
            scans.incrementAndGet()
            if (it == "old") scan.block()
            true
        }

        val first = async(Dispatchers.IO) { select() }
        try {
            scan.awaitStarted()
            val waiting = async(start = CoroutineStart.UNDISPATCHED) { select() }
            installed = listOf(app("new"))
            cache.invalidate()
            assertEquals(listOf("new"), withTimeout(5_000) { select() })
            assertFalse(first.isCompleted)
            scan.release()
            withTimeout(5_000) {
                assertEquals(listOf("new"), first.await())
                assertEquals(listOf("new"), waiting.await())
            }
            assertEquals(listOf("new"), select())
            assertEquals(2, scans.get())
        } finally {
            scan.release()
        }
    }

    @Test
    fun `an unreadable package is omitted once and retried in the same generation`() = runBlocking {
        val cache = PackageScanCache { listOf(app("one"), app("two")) }
        var reads = 0
        suspend fun select() = cache.getChinaPackageNames {
            if (++reads == 1) null else true
        }

        assertEquals(listOf("two"), select())
        assertEquals(listOf("one", "two"), select())
        assertEquals(listOf("one", "two"), select())
        assertEquals(4, reads)
    }

    @Test
    fun `failed China scan releases its readers and can retry without reloading packages`() = runBlocking {
        val scan = BlockingScan()
        val loads = AtomicInteger()
        val cache = PackageScanCache {
            loads.incrementAndGet()
            listOf(app("one"))
        }
        val scans = AtomicInteger()
        suspend fun select() = cache.getChinaPackageNames {
            if (scans.incrementAndGet() == 1) {
                scan.block()
                error("Unavailable")
            }
            true
        }

        val first = async(Dispatchers.IO) { runCatching { select() } }
        try {
            scan.awaitStarted()
            val waiting = async(start = CoroutineStart.UNDISPATCHED) { runCatching { select() } }
            scan.release()
            withTimeout(5_000) {
                assertEquals("Unavailable", first.await().exceptionOrNull()?.message)
                assertEquals("Unavailable", waiting.await().exceptionOrNull()?.message)
                assertEquals(listOf("one"), select())
            }
            assertEquals(1, loads.get())
            assertEquals(2, scans.get())
        } finally {
            scan.release()
        }
    }

    @Test
    fun `cancelling a waiting China selection leaves the shared scan intact`() = runBlocking {
        val scan = BlockingScan()
        val scans = AtomicInteger()
        val cache = PackageScanCache { listOf(app("one")) }
        suspend fun select() = cache.getChinaPackageNames {
            if (scans.incrementAndGet() == 1) scan.block()
            true
        }

        val first = async(Dispatchers.IO) { select() }
        try {
            scan.awaitStarted()
            val waiting = async(start = CoroutineStart.UNDISPATCHED) { select() }
            waiting.cancel()
            withTimeout(5_000) { waiting.join() }
            scan.release()
            assertEquals(listOf("one"), first.await())
            assertEquals(listOf("one"), select())
            assertEquals(1, scans.get())
        } finally {
            scan.release()
        }
    }

    @Test
    fun `cancelling the China scan owner discards even the last package result`() = runBlocking {
        val scan = BlockingScan()
        val scans = AtomicInteger()
        val cache = PackageScanCache { listOf(app("one")) }
        suspend fun select() = cache.getChinaPackageNames {
            if (scans.incrementAndGet() == 1) scan.block()
            true
        }

        val first = async(Dispatchers.IO) { select() }
        try {
            scan.awaitStarted()
            val waiting = async(start = CoroutineStart.UNDISPATCHED) { runCatching { select() } }
            first.cancel()
            scan.release()
            withTimeout(5_000) {
                first.join()
                assertTrue(waiting.await().exceptionOrNull() is CancellationException)
                assertEquals(listOf("one"), select())
            }
            assertEquals(2, scans.get())
        } finally {
            scan.release()
        }
    }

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

    private fun packages(label: String) = listOf(app("com.example.app", label))

    private fun app(name: String, label: String = name) = InstalledPackage(
        packageName = name,
        label = label,
        system = false,
        internet = true,
        lastUpdateTime = 0,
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
