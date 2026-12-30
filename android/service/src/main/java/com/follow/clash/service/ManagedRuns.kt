package com.follow.clash.service

import com.follow.clash.common.RunId
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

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

    fun attach(id: RunId, tunnel: Tunnel?, admitted: () -> Boolean) = submit {
        if (attached != null && admitted()) closeAttached()
        if (!admitted()) {
            tunnel?.discard()
            error("The run ended before its tunnel was handed over")
        }
        if (tunnel == null) return@submit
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
        val cleanup = CompletableDeferred<Result<Unit>>()
        calls.execute { cleanup.complete(runCatching(stop)) }
        // Only the receipt expires. Both VPN and proxy starts queue behind the actual cleanup.
        withTimeoutOrNull(2_000L) { cleanup.await() }?.getOrThrow()
    }

    private fun submit(action: () -> Unit) {
        CompletableFuture.supplyAsync({ runCatching(action) }, calls).join().getOrThrow()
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
        val held = AtomicBoolean(true)
        var modules = false
    }

    private val lock = Any()

    @Volatile
    private var opened: Run? = null

    fun start(id: RunId, options: VpnOptions, admitted: () -> Boolean) {
        val run = Run(id)
        try {
            synchronized(lock) {
                opened?.let(::release)
                opened = run
                resources.startModules()
                run.modules = true
            }
            val tunnel = resources.openTunnel(options)
            tunnels.attach(id, tunnel) { run.held.get() && admitted() }
            check(run.held.get()) { "The run ended while its tunnel was being attached" }
        } catch (error: Exception) {
            synchronized(lock) { release(run) }
            throw error
        }
    }

    fun holds(id: RunId): Boolean = opened?.let { it.id == id && it.held.get() } == true

    fun end(): RunId? {
        val run = opened ?: return null
        val wasHeld = run.held.getAndSet(false)
        synchronized(lock) { release(run) }
        return run.id.takeIf { wasHeld }
    }

    private fun release(run: Run) {
        if (opened !== run) return
        run.held.set(false)
        try {
            if (run.modules) resources.stopModules()
        } finally {
            tunnels.detach(run.id)
            opened = null
        }
    }
}
