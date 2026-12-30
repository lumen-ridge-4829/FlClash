package com.follow.clash

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import com.follow.clash.common.GlobalState
import com.follow.clash.common.intent
import com.follow.clash.core.Core
import com.follow.clash.service.ManagedService
import com.follow.clash.service.NetworkObserver
import com.follow.clash.service.ProxyService
import com.follow.clash.service.StandbyService
import com.follow.clash.service.VpnService
import com.follow.clash.service.stopServiceListener
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

object ServiceController {
    internal val runner = ServiceRunner(
        system = createAndroidServiceSystem(),
        log = GlobalState::log,
        onLost = ServiceState.machine::handleBindingLost,
    )

    suspend fun quickSetup(
        initParams: String,
        replay: String,
    ): Result<Unit> = runCatching {
        NetworkObserver.start()
        suspendCancellableCoroutine { continuation ->
            Core.quickSetup(initParams, replay, SystemCaStore::trusts) { error ->
                if (error == null) continuation.resume(Unit) else continuation.resumeWithException(error)
            }
        }
    }
}

private fun createAndroidServiceSystem(): ServiceSystem = object : ServiceSystem {
    override suspend fun bind(mode: ServiceMode, onLost: (String) -> Unit): ServiceBinding {
        val intent = when (mode) {
            ServiceMode.VPN -> VpnService::class.intent
            ServiceMode.PROXY -> ProxyService::class.intent
        }
        return ManagedServiceBinding(intent, onLost).also { it.bind() }
    }

    override fun stopServices() {
        stopUnboundVpn()
        stop(ProxyService::class.intent)
    }

    private fun stop(intent: Intent) {
        try {
            GlobalState.application.stopService(intent)
        } catch (error: CancellationException) {
            throw error
        } catch (error: RuntimeException) {
            GlobalState.log("Unable to stop ${intent.component?.className}: $error")
        }
    }

    override fun stopUnboundVpn() = stop(VpnService::class.intent)

    override fun startListener(): Result<Unit> = Core.startListener()

    override suspend fun stopListener() = stopServiceListener()

    override suspend fun bindStandby(onLost: (String) -> Unit): StandbyBinding {
        return StandbyServiceBinding(StandbyService::class.intent, onLost)
    }

    override fun stopStandbyService() = stop(StandbyService::class.intent)
}

private class StandbyServiceBinding(
    private val intent: Intent,
    private val onDisconnected: (String) -> Unit,
) : ServiceConnection, StandbyBinding {
    private val serviceState = MutableStateFlow<Result<StandbyService>?>(null)
    private var registered = false

    override suspend fun startStandby() {
        withContext(Dispatchers.Main.immediate) {
            registered = true
            check(GlobalState.application.bindService(
                intent,
                this@StandbyServiceBinding,
                Context.BIND_AUTO_CREATE,
            )) { "bindService(StandbyService) failed" }
            serviceState.filterNotNull().first().getOrThrow().startStandby()
        }
    }

    override suspend fun release() {
        withContext(NonCancellable + Dispatchers.Main.immediate) {
            if (!registered) return@withContext
            registered = false
            try {
                serviceState.value?.getOrNull()?.stopStandby()
            } finally {
                serviceState.value = null
                GlobalState.application.unbindService(this@StandbyServiceBinding)
            }
        }
    }

    override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
        if (!registered || serviceState.value != null) return
        runCatching {
            (binder as? StandbyService.LocalBinder)?.service
                ?: error("Unsupported standby binder")
        }.onSuccess { service ->
            serviceState.value = Result.success(service)
        }.onFailure { error ->
            disconnect(error.message.orEmpty())
        }
    }

    override fun onServiceDisconnected(name: ComponentName?) {
        disconnect("Standby service disconnected")
    }

    override fun onBindingDied(name: ComponentName?) {
        disconnect("Standby service binding died")
    }

    override fun onNullBinding(name: ComponentName?) {
        disconnect("Standby service returned an empty binder")
    }

    private fun disconnect(message: String) {
        if (!registered || serviceState.value?.isFailure == true) return
        serviceState.value = Result.failure(IllegalStateException(message))
        onDisconnected(message)
    }
}

private class ManagedServiceBinding(
    private val intent: Intent,
    private val onDisconnected: (String) -> Unit,
) : ServiceConnection, ServiceBinding {
    private val serviceState = MutableStateFlow<Result<ManagedService>?>(null)
    private var isBound = false

    suspend fun bind() {
        withContext(Dispatchers.Main.immediate) {
            serviceState.value = null
            isBound = GlobalState.application.bindService(
                intent,
                this@ManagedServiceBinding,
                Context.BIND_AUTO_CREATE,
            )
            check(isBound) { "bindService() failed" }
        }
    }

    override suspend fun service(): ManagedService = withTimeout(CONNECTION_TIMEOUT_MILLIS) {
        serviceState.filterNotNull().first().getOrThrow()
    }

    override fun connectedService(): ManagedService? = serviceState.value?.getOrNull()

    override fun unbind() {
        serviceState.value = null
        if (!isBound) return
        isBound = false
        mainHandler.post {
            runCatching { GlobalState.application.unbindService(this) }
                .onFailure { GlobalState.log("Unable to unbind background service: $it") }
        }
    }

    override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
        runCatching {
            when (binder) {
                is VpnService.LocalBinder -> binder.service
                is ProxyService.LocalBinder -> binder.service
                null -> error("Binder is empty")
                else -> error("Unsupported service binder: ${binder.javaClass.name}")
            }
        }.onSuccess { service ->
            serviceState.value = Result.success(service)
        }.onFailure { error ->
            disconnect(error.message.orEmpty())
        }
    }

    override fun onServiceDisconnected(name: ComponentName?) {
        disconnect("Service disconnected")
    }

    override fun onBindingDied(name: ComponentName?) {
        disconnect("Service binding died")
    }

    override fun onNullBinding(name: ComponentName?) {
        disconnect("Service returned an empty binder")
    }

    private fun disconnect(message: String) {
        serviceState.value = Result.failure(IllegalStateException(message))
        onDisconnected(message)
    }

    private companion object {
        const val CONNECTION_TIMEOUT_MILLIS = 5_000L
        val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    }
}
