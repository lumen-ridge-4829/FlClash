package com.follow.clash.packages

import com.follow.clash.models.InstalledPackage
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import java.util.concurrent.atomic.AtomicReference

internal class PackageScanCache(private val load: () -> List<InstalledPackage>) {
    private class Generation {
        val packages = AtomicReference<CompletableDeferred<List<InstalledPackage>>?>()
        val china = AtomicReference<CompletableDeferred<List<String>>?>()
    }

    @Volatile
    private var generation = Generation()

    fun invalidate() {
        generation = Generation()
    }

    suspend fun get(): List<InstalledPackage> = read(Generation::packages) { load() }

    suspend fun getChinaPackageNames(matches: (String) -> Boolean?): List<String> =
        read(Generation::china) { current ->
            val packages = get()
            val context = currentCoroutineContext()
            var complete = true
            val names = buildList {
                for (app in packages) {
                    if (current !== generation) break
                    context.ensureActive()
                    when (matches(app.packageName)) {
                        true -> add(app.packageName)
                        false -> Unit
                        null -> complete = false
                    }
                }
            }
            // A read failure counts as a miss for this request only.
            if (!complete) current.china.set(null)
            names
        }

    private suspend fun <T> read(
        slot: (Generation) -> AtomicReference<CompletableDeferred<T>?>,
        scan: suspend (Generation) -> T,
    ): T {
        while (true) {
            val current = generation
            val reference = slot(current)
            val pending = reference.get()
            val result = pending ?: CompletableDeferred()
            if (pending == null) {
                if (!reference.compareAndSet(null, result)) continue
                try {
                    val value = scan(current)
                    currentCoroutineContext().ensureActive()
                    result.complete(value)
                } catch (error: Throwable) {
                    reference.compareAndSet(result, null)
                    result.completeExceptionally(error)
                }
            }
            val value = result.await()
            if (current === generation) return value
        }
    }
}
