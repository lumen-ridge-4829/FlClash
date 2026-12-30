package com.follow.clash.packages

import com.follow.clash.models.InstalledPackage
import kotlinx.coroutines.CompletableDeferred
import java.util.concurrent.atomic.AtomicReference

internal class PackageScanCache(private val load: () -> List<InstalledPackage>) {
    private class Version(
        val number: Long,
        val scan: CompletableDeferred<List<InstalledPackage>>? = null,
    )

    private val version = AtomicReference(Version(0))

    fun invalidate() {
        version.updateAndGet { Version(it.number + 1) }
    }

    suspend fun get(): List<InstalledPackage> {
        while (true) {
            val current = version.get()
            val scan = current.scan ?: CompletableDeferred()
            if (current.scan == null) {
                val pending = Version(current.number, scan)
                if (!version.compareAndSet(current, pending)) continue
                try {
                    scan.complete(load())
                } catch (error: Throwable) {
                    version.compareAndSet(pending, Version(current.number))
                    scan.completeExceptionally(error)
                }
            }
            val packages = scan.await()
            if (version.get().number == current.number) return packages
        }
    }
}
