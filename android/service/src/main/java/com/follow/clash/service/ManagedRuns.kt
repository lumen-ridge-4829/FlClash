package com.follow.clash.service

import com.follow.clash.common.RunId
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.Executor
import java.util.concurrent.Executors

interface RunResources {
    fun startModules()

    fun stopModules()

    /** Null for a service that has none. */
    fun openTunnel(options: VpnOptions): Tunnel?
}

interface Tunnel {
    fun attach()

    fun discard()

    fun detach()
}

/** The Core has one tunnel across service instances. Only the serial executor touches its owner. */
internal class TunnelQueue(private val calls: Executor) {
    private class Attached(val id: RunId, val tunnel: Tunnel)

    private var attached: Attached? = null
    private var listenerStop: Deferred<*>? = null

    suspend fun start(id: RunId, ended: Deferred<Unit>, admitted: () -> Boolean, open: () -> Tunnel?) {
        fun wanted() = !ended.isCompleted && admitted()
        val result = CompletableDeferred<Result<Unit>>()
        calls.execute {
            val outcome = runCatching {
                if (attached != null && wanted()) closeAttached()
                check(wanted()) { "The run ended before opening its tunnel" }
                val tunnel = open() ?: return@runCatching
                attach(id, tunnel, ::wanted)
            }
            result.complete(outcome)
        }
        select<Unit> {
            ended.onAwait { error("The run ended while waiting for its tunnel") }
            result.onAwait { it.getOrThrow() }
        }
    }

    private fun attach(id: RunId, tunnel: Tunnel, admitted: () -> Boolean) {
        if (!admitted()) {
            tunnel.discard()
            error("The run ended before its tunnel was handed over")
        }
        attached = Attached(id, tunnel)
        tunnel.attach()
    }

    fun detach(id: RunId) = calls.execute {
        if (attached?.id == id) closeAttached()
    }

    private fun closeAttached() {
        val active = attached ?: return
        active.tunnel.detach()
        attached = null
    }

    suspend fun stopListener(stop: () -> Unit) {
        if (listenerStop?.isCompleted == false) return
        val cleanup = CompletableDeferred<Result<Unit>>()
        listenerStop = cleanup
        calls.execute { cleanup.complete(runCatching(stop)) }
        // Only the receipt expires. Both VPN and proxy starts queue behind the actual cleanup.
        withTimeoutOrNull(2_000L) { cleanup.await() }?.getOrThrow()
    }
}

internal val serviceTunnels = TunnelQueue(
    Executors.newSingleThreadExecutor { task -> Thread(task, "vpn-tunnel").apply { isDaemon = true } },
)

class ManagedRuns internal constructor(
    private val resources: RunResources,
    private val tunnels: TunnelQueue,
) {
    constructor(resources: RunResources) : this(resources, TunnelQueue(Executor { it.run() }))

    private class Run(val id: RunId) {
        val ended = CompletableDeferred<Unit>()
        var modules = false
    }

    private val lock = Any()

    @Volatile
    private var opened: Run? = null

    suspend fun start(id: RunId, options: VpnOptions, admitted: () -> Boolean) {
        val run = Run(id)
        try {
            synchronized(lock) {
                opened?.let(::release)
                opened = run
                resources.startModules()
                run.modules = true
            }
            tunnels.start(id, run.ended, admitted) { resources.openTunnel(options) }
            check(!run.ended.isCompleted) { "The run ended while its tunnel was being attached" }
        } catch (error: Exception) {
            synchronized(lock) { release(run) }
            throw error
        }
    }

    fun holds(id: RunId): Boolean = opened?.let { it.id == id && !it.ended.isCompleted } == true

    fun end(): RunId? {
        val run = opened ?: return null
        val wasHeld = run.ended.complete(Unit)
        synchronized(lock) { release(run) }
        return run.id.takeIf { wasHeld }
    }

    private fun release(run: Run) {
        if (opened !== run) return
        run.ended.complete(Unit)
        try {
            if (run.modules) resources.stopModules()
        } finally {
            tunnels.detach(run.id)
            opened = null
        }
    }
}
