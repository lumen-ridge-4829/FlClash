package com.follow.clash

import com.follow.clash.common.RunId
import com.follow.clash.service.ManagedService
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.job
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.random.Random

internal enum class ServiceMode {
    VPN,
    PROXY,
    ;

    companion object {
        fun of(options: VpnOptions): ServiceMode = if (options.enable) VPN else PROXY
    }
}

internal interface StandbyBinding {
    suspend fun startStandby()

    suspend fun release()
}

internal interface ServiceSystem {
    /** [onLost] may come on any thread, even before this returns. */
    suspend fun bind(mode: ServiceMode, onLost: (String) -> Unit): ServiceBinding

    fun stopServices()

    fun stopUnboundVpn()

    fun startListener(): Result<Unit>

    suspend fun stopListener()

    suspend fun bindStandby(onLost: (String) -> Unit): StandbyBinding

    fun stopStandbyService()
}

internal interface ServiceBinding {
    /** Waits for the connection; fails once it is lost or does not come in time. */
    suspend fun service(): ManagedService

    fun connectedService(): ManagedService?

    fun unbind()
}

internal class ServiceRunner(
    private val system: ServiceSystem,
    private val log: (String) -> Unit,
    private val onLost: (stillBound: () -> Boolean, release: suspend () -> Unit) -> Unit,
) {
    private val generation = Random.nextLong()

    private class Bound(val mode: ServiceMode) {
        @Volatile
        var binding: ServiceBinding? = null

        // Stays set: Android may reconnect the same connection with a service that has no run.
        @Volatile
        var lost = false

        @Volatile
        var starting: Job? = null
    }

    @Volatile
    private var bound: Bound? = null
    @Volatile
    private var standby: Standby? = null
    private var serial = 0L

    val bindingIdentity: Any? get() = bound

    fun withdrawStart() = bound?.starting?.cancel()

    fun stopUnboundVpn() = system.stopUnboundVpn()

    private class Standby {
        var binding: StandbyBinding? = null
        @Volatile var lost = false
    }

    suspend fun startStandby(onDisconnect: (Any) -> Unit): Result<Unit> {
        standby?.let {
            if (!it.lost) return Result.success(Unit)
            stopStandby()
        }
        val owner = Standby()
        standby = owner
        var started = false
        return try {
            withTimeoutOrNull(5_000L) {
                val binding = system.bindStandby { message ->
                    owner.lost = true
                    if (standby === owner) {
                        log(message)
                        onDisconnect(owner)
                    }
                }
                owner.binding = binding
                check(!owner.lost)
                binding.startStandby()
            } ?: error("Standby connection timed out")
            check(!owner.lost)
            started = true
            Result.success(Unit)
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            log("Unable to start standby service: $error")
            Result.failure(error)
        } finally {
            if (!started) stopStandby()
        }
    }

    suspend fun stopStandby(owner: Any? = standby): Boolean {
        val current = standby?.takeIf { it === owner } ?: return false
        standby = null
        try {
            current.binding?.release()
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            log("Unable to release standby service: $error")
        } finally {
            system.stopStandbyService()
        }
        return true
    }

    suspend fun retire() {
        if (bound?.lost == true) release() else stop()
    }

    suspend fun start(
        options: VpnOptions,
        listen: Boolean,
        admitted: () -> Boolean,
        commit: (RunId) -> Boolean,
    ): Boolean {
        val mode = ServiceMode.of(options)
        val reusable = bound?.takeUnless { it.lost || it.mode != mode }
        val retired = bound.takeIf { reusable == null }?.also { bound = null }
        val owner = reusable ?: bindFor(mode, retired) ?: return false
        val run = RunId(generation, ++serial)
        return runCatching {
            val service = requireNotNull(owner.binding).service()
            val wanted = { !owner.lost && admitted() }
            coroutineScope {
                owner.starting = coroutineContext.job
                try {
                    check(wanted()) { "A newer request no longer wants this service" }
                    service.start(run, options, wanted)
                } finally {
                    owner.starting = null
                }
            }
            if (listen) system.startListener().getOrThrow()
            check(commit(run)) { "The run ended before its commit" }
        }.onFailure { error ->
            log("Unable to start background service: $error")
            owner.binding?.connectedService()?.let { service ->
                runCatching(service::stop).onFailure {
                    log("Unable to clean up failed background service start: $it")
                }
            }
            release()
        }.isSuccess
    }

    fun holds(run: RunId): Boolean =
        bound?.takeUnless { it.lost }?.binding?.connectedService()?.holds(run) == true

    suspend fun stop() {
        tearDown(bound)
        release(unbind = false)
    }

    private suspend fun bindFor(mode: ServiceMode, retired: Bound?): Bound? {
        if (retired != null) {
            tearDown(retired)
        }
        val next = Bound(mode)
        bound = next
        return runCatching {
            next.binding = system.bind(mode) { message -> lose(next, message) }
            next
        }.getOrElse { error ->
            log("Unable to bind background service: $error")
            release()
            null
        }
    }

    private fun lose(lost: Bound, message: String) {
        lost.lost = true
        lost.starting?.cancel()
        onLost({ bound === lost }) {
            if (bound === lost) {
                log("Background service disconnected: $message")
                release()
            }
        }
    }

    // A service the system started itself — always-on VPN, or the sticky restart
    // after the process was killed — outlives every binding this process holds, so
    // unbinding alone leaves the tunnel up while the app reports it stopped.
    private suspend fun tearDown(target: Bound?) {
        target?.binding?.let { binding ->
            runCatching { binding.service().stop() }
                .onFailure { log("Unable to stop background service: $it") }
            binding.unbind()
        }
        system.stopServices()
    }

    // The Core listens exactly while a run exists, so every path that ends one closes it.
    private suspend fun release(unbind: Boolean = true) {
        if (unbind) bound?.binding?.unbind()
        try {
            system.stopListener()
        } finally {
            bound = null
        }
    }
}
