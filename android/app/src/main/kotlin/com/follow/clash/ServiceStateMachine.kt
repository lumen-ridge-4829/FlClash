package com.follow.clash

import com.follow.clash.common.BroadcastAction
import com.follow.clash.common.RunId
import com.follow.clash.common.RunIntentArbiter
import com.follow.clash.common.runIdOf
import com.follow.clash.models.RunObservation
import com.follow.clash.models.SharedState
import com.follow.clash.models.StoredState
import com.follow.clash.plugins.ServiceChannel
import com.follow.clash.service.models.VpnOptions
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Deferred
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

private typealias OpenRun = suspend (RunRequest, VpnOptions, StartKind, StoredState?) -> Unit

private enum class StartKind { START, RESTART }

/**
 * Callers request a transition; the newest request always wins. No step assigns [runState]:
 * [publish] derives it from the latest intent, the transition in flight and what the host really
 * runs, so no path can leave it claiming a service that is not there.
 */
internal class ServiceStateMachine(private val host: ServiceStateHost) {
    val spool: UsageSpool get() = host.spool
    private val arbiter = RunIntentArbiter()
    private var intent = 0L
    private var outstanding = 0
    private var failure: ServiceFailure? = null
    private var sequence = 0L
    private val publications = MutableStateFlow<Observation?>(null)
    val changes = publications.asStateFlow()

    private val mutableRunState = MutableStateFlow(RunState.STOPPED)
    private val mutableTileState = MutableStateFlow(TileState.INACTIVE)
    private val transitionLock = Mutex()
    private val startPreparationLock = Mutex()
    private val settings = ServiceSettings(host)
    private val sharedState get() = settings.current

    /** Guards taking a new intent against everything that decides which run answers it. */
    private val runLock = Any()
    private val runner get() = host.runner

    @Volatile
    var runtime: ServiceRuntime? = null
        private set

    private var ssidKnown = false
    private var currentSsid: String? = null

    @Volatile
    private var coreReady = false

    private var pendingConsent: VpnConsentRequest? = null
    private var pausedRun: RunId? = null
    private var standbyRetry: Job? = null
    private var retries = 0

    @Volatile
    private var transition: RunState? = null

    val runState = mutableRunState.asStateFlow()
    val tileState = mutableTileState.asStateFlow()

    val isRunRequested: Boolean get() = arbiter.isRunningRequested

    private sealed interface Delivery {
        data object Offered : Delivery
        data object Preparing : Delivery
        data object Paused : Delivery
        class Submitted(val work: Job) : Delivery
    }

    private class Command(
        var channel: ServiceChannel?,
        val revision: Int?,
        val request: RunRequest,
        var open: OpenRun,
        var delivery: Delivery = Delivery.Preparing,
        val control: Int? = revision,
    )

    // Publish the job with its request under runLock, then start it outside the lock.
    private fun <T> Command.submit(block: suspend () -> T): Deferred<T> =
        tracked(block).also { delivery = Delivery.Submitted(it) }

    private fun <T> tracked(block: suspend () -> T): Deferred<T> {
        outstanding++
        return host.scope.async(start = CoroutineStart.LAZY) {
            try {
                block()
            } finally {
                synchronized(runLock) {
                    outstanding--
                    publish()
                }
            }
        }
    }

    private var command: Command? = null

    fun attached(channel: ServiceChannel) = host.channel() === channel && !channel.detached

    fun changeAttachment(switch: () -> Unit): ServiceChannel? {
        val (prior, cleanup) = synchronized(runLock) {
            val old = host.channel()
            switch()
            old to old?.let { relinquish(it, null) }
        }
        cleanup?.start()
        return prior
    }

    fun revision(channel: ServiceChannel) = synchronized(runLock) {
        command?.takeIf { it.channel === channel }?.revision
    }

    /**
     * A bound service was lost, on any thread. Its run is stopped before this returns, so whatever
     * arrives next finds it so; only [release] waits for the transition in flight.
     */
    fun handleBindingLost(stillBound: () -> Boolean, release: suspend () -> Unit) {
        val stopped = synchronized(runLock) {
            if (!stillBound()) return
            val lost = runtime
            runtime = null
            settleStopped(lost?.satisfiedBy)
        }
        host.scope.launch {
            transitionLock.withLock {
                if (stillBound()) transitioning(RunState.STOPPING) { release() }
            }
            stopped?.let { notifyStopped(it) }
        }
    }

    fun handleStartAction() = systemAction(true)
    fun handleStopAction() = systemAction(false)
    fun handleToggleAction() = systemAction(null)
    fun handleBootCompleted() = systemAction(true, ::boot)

    private fun isSsidExcluded(): Boolean = currentSsid in sharedState.excludeSSIDs

    private fun systemAction(running: Boolean?, open: OpenRun = ::ordinary): Deferred<Unit> {
        var wake: ServiceChannel? = null
        var native: Deferred<Unit>? = null
        lateinit var stopping: Deferred<Boolean>
        val request = change {
            val channel = host.channel()?.takeUnless { it.detached }
            val prior = currentCommand()
            val isPaused = !isRunRequested && prior?.delivery is Delivery.Paused
            val start = running ?: !(isRunRequested || isPaused)
            if (start) {
                if (host.developerBuild && channel == null) return CompletableDeferred(Unit)
                if (open == ::boot && (isRunRequested || prior != null)) return CompletableDeferred(Unit)
                if (isRunRequested && prior?.open != ::boot) return CompletableDeferred(Unit)
            } else if (!isRunRequested && prior == null) return CompletableDeferred(Unit)
            replace(start).also { request ->
                if (start) {
                    wake = channel
                    val cmd = Command(channel, channel?.let(::revision), request, open, Delivery.Offered,
                        command?.takeIf { it.channel === channel }?.control)
                    command = cmd
                    if (channel == null) native = cmd.submit { startNatively(request, open, needSetup = true) }
                } else stopping = prior.retirement(request)
            }
        }
        native?.let {
            it.start()
            return it
        }
        wake?.let { channel ->
            channel.wake { release(channel, request) }
            return CompletableDeferred(Unit)
        }
        return host.scope.async {
            host.showToast(sharedState.stopTip)
            if (stopping.await()) notifyStopped(request)
        }
    }

    fun release(channel: ServiceChannel, offer: RunRequest? = null) {
        synchronized(runLock) { relinquish(channel, offer) }?.start()
    }

    private fun relinquish(channel: ServiceChannel, offer: RunRequest?): Job? {
        val cmd = command?.takeIf { it.channel === channel } ?: return null
        if (offer == null) cmd.channel = null
        else if (cmd.request !== offer || cmd.delivery != Delivery.Offered) return null
        if (!isCurrent(cmd.request) || cmd.delivery is Delivery.Submitted || cmd.delivery is Delivery.Paused) {
            publish()
            return null
        }
        val request = cmd.request
        var stopped: RunRequest? = null
        val work = cmd.submit {
            val terminal = stopped
            if (terminal != null) {
                reconcileStopped()
                notifyStopped(terminal)
            } else if (!transitionLock.withLock { adopt(request, null) }) abandon(request)
        }
        if (liveRuntime() == null) stopped = settleStopped(request) else publish()
        return work
    }

    fun handleBroadcast(action: BroadcastAction, extra: (String) -> Long?) = when (action) {
        BroadcastAction.VPN_START_REQUESTED -> if (host.developerBuild) {
            host.scope.async { transitionLock.withLock { runner.stopUnboundVpn() } }
        } else handleStartAction()
        BroadcastAction.VPN_REVOKED -> runIdOf(extra)?.let { handleRevoke(it) } ?: CompletableDeferred(Unit)
    }

    fun handleTunFault(run: RunId, reason: String) = handleRevoke(run, ServiceFailure.Tun(reason))

    private fun handleRevoke(run: RunId, fault: ServiceFailure.Tun? = null): Deferred<Unit> {
        val (stopped, binding) = synchronized(runLock) {
            if (fault == null && pausedRun == run && currentCommand()?.delivery is Delivery.Paused) {
                return handleStopAction()
            }
            // The system revokes and detaches the tunnel before broadcasting. A Core fault still has its run.
            val candidate = if (fault == null) runtime else liveRuntime()
            val revoked = candidate?.takeIf { it.run == run } ?: return CompletableDeferred(Unit)
            runtime = null
            settleStopped(revoked.satisfiedBy) to runner.bindingIdentity
        }
        return host.scope.async {
            transitionLock.withLock {
                if (runtime == null && binding != null && runner.bindingIdentity === binding) stopLocked()
                publish()
            }
            if (stopped != null && isCurrent(stopped)) {
                if (fault == null) host.showToast(sharedState.stopTip)
                notifyStopped(stopped, fault)
            }
        }
    }

    private fun currentCommand() = command?.takeIf { isCurrent(it.request) }

    fun restore(channel: ServiceChannel, revision: Int, autoRun: Boolean): Deferred<Long?> {
        val (observer, work) = synchronized(runLock) {
            val active = currentCommand()
            val submitted = active?.delivery
            if (submitted !is Delivery.Submitted || submitted.work.isCompleted ||
                liveRuntime()?.satisfiedBy === active.request
            ) {
                return CompletableDeferred(value = claimRestore(channel, revision, autoRun))
            }
            val next = Command(channel, revision, active.request, active.open, submitted)
            command = next
            publish()
            next to submitted.work
        }
        return host.scope.async {
            work.join()
            synchronized(runLock) {
                if (currentCommand() !== observer || observer.channel !== channel || !attached(channel)) null
                else claimRestore(channel, revision, false)
            }
        }
    }

    private fun Command?.accepts(channel: ServiceChannel, expected: Int?) =
        this?.channel === channel && control == expected && delivery != Delivery.Offered

    fun requestStop(channel: ServiceChannel, expected: Int?): Deferred<Boolean> {
        lateinit var stopping: Deferred<Boolean>
        change {
            val prior = currentCommand()
            if (expected != null && !prior.accepts(channel, expected)) return CompletableDeferred(false)
            replace(false).also { stopping = prior.retirement(it) }
        }
        return stopping.also { it.start() }
    }

    private fun issue(channel: ServiceChannel, revision: Int, open: OpenRun): RunRequest =
        replace(true).also { command = Command(channel, revision, it, open) }

    private fun claimRestore(channel: ServiceChannel, revision: Int, autoRun: Boolean): Long? {
        var time = 0L
        change {
            val prior = currentCommand()
            if (prior?.delivery is Delivery.Paused) {
                if (!ssidKnown || isSsidExcluded()) {
                    command = Command(channel, revision, prior.request, prior.open, Delivery.Paused)
                    return@change prior.request
                }
                return@change issue(channel, revision, prior.open)
            }
            val live = liveRuntime()
            if (isRunRequested && live?.satisfiedBy !== arbiter.current() ||
                !isRunRequested && (!autoRun || prior != null)
            ) return null
            time = live?.startedAtMillis ?: 0L
            issue(channel, revision, ::ordinary)
        }
        return time
    }

    fun claimStart(channel: ServiceChannel, revision: Int) {
        change { issue(channel, revision, ::ordinary) }
    }

    fun take(channel: ServiceChannel, revision: Int): Boolean = synchronized(runLock) {
        val offered = currentCommand()
        if (offered?.channel !== channel || offered.delivery != Delivery.Offered) return false
        command = Command(channel, revision, offered.request, offered.open)
        publish()
        true
    }

    fun pause(channel: ServiceChannel, revision: Int, expected: Int?): Boolean {
        change {
            val previous = currentCommand() ?: return false
            if (!previous.accepts(channel, expected)) return false
            coreReady = true
            if (previous.delivery is Delivery.Paused) {
                command = Command(channel, revision, previous.request, previous.open, Delivery.Paused)
                return@change null
            }
            val req = replace(false)
            command = Command(channel, revision, req, previous.open, Delivery.Paused)
            tracked { enterStandbyAndStopActive(req, previous) }
        }?.start()
        return true
    }

    fun resume(channel: ServiceChannel, revision: Int, expected: Int?): Boolean {
        change {
            val previous = currentCommand()
            if (!previous.accepts(channel, expected) || isSsidExcluded()) return false
            issue(channel, revision, requireNotNull(previous).open)
        }
        return true
    }

    fun restart(channel: ServiceChannel, revision: Int, expected: Int, run: RunId): Deferred<Boolean> {
        lateinit var work: Deferred<Boolean>
        change {
            val previous = currentCommand()
            val live = liveRuntime()
            val options = sharedState.vpnOptions
            if (!previous.accepts(channel, expected) || previous?.delivery !is Delivery.Submitted ||
                transition != null || live?.run != run || live.satisfiedBy !== previous.request || options == null
            ) return CompletableDeferred(false)
            val request = replace(true)
            val cmd = Command(channel, revision, request, ::ordinary, control = expected)
            command = cmd
            work = cmd.submit {
                start(request, options, StartKind.RESTART, ::ordinary)
                synchronized(runLock) { liveRuntime()?.satisfiedBy === request }
            }
            request
        }
        work.start()
        return work
    }

    fun finish(
        channel: ServiceChannel,
        revision: Int,
        deliver: Boolean,
    ): Deferred<Unit> {
        val result = synchronized(runLock) {
            val cmd = currentCommand()
            val eligible = cmd?.channel === channel && cmd.revision == revision && when (cmd.delivery) {
                Delivery.Preparing -> cmd.request.running
                Delivery.Paused -> deliver
                else -> false
            }
            if (!eligible) return CompletableDeferred(Unit)
            if (deliver) {
                coreReady = true
                if (isSsidExcluded() || cmd.delivery is Delivery.Paused &&
                    !ssidKnown && sharedState.excludeSSIDs.isNotEmpty()
                ) {
                    val work = pauseForPolicy(cmd)
                    publish()
                    return@synchronized work
                }
            }
            val request = if (cmd.delivery is Delivery.Paused) replace(true) else cmd.request
            val open = cmd.open
            val options = if (deliver) sharedState.vpnOptions else null
            val activeCmd = if (request !== cmd.request) {
                Command(channel, revision, request, open, Delivery.Preparing, cmd.control).also { command = it }
            } else cmd
            activeCmd.submit {
                if (transitionLock.withLock { adopt(request, options) }) return@submit
                if (options == null) abandon(request)
                else start(request, options, StartKind.START, open)
            }
        }
        return result.also { it.start() }
    }

    private fun liveRuntime() = runtime?.takeIf { it.satisfiedBy != null && runner.holds(it.run) }

    fun hydrateStoredPolicy() = settings.hydrateStoredPolicy()

    fun onSsidChanged(ssid: String?) {
        val work = change {
            if (ssidKnown && currentSsid == ssid) return
            ssidKnown = true
            currentSsid = ssid
            planOnDemandLocked()
        }
        work?.start()
    }

    private fun planOnDemandLocked(): Job? {
        val active = currentCommand() ?: return null
        val live = liveRuntime()
        if (isSsidExcluded()) {
            if (active.delivery is Delivery.Paused || (!isRunRequested && live == null)) return null
            if (active.channel != null && active.delivery !is Delivery.Submitted && live == null) {
                return null
            }
            return pauseForPolicy(active)
        }
        if (active.delivery !is Delivery.Paused) return null
        val request = replace(true)
        val cmd = Command(active.channel, active.revision, request, active.open, control = active.control)
        command = cmd
        return cmd.submit { startNatively(request, active.open, needSetup = !coreReady) }
    }

    private fun pauseForPolicy(prior: Command): Deferred<Unit> {
        val request = if (prior.request.running) replace(false) else prior.request
        command = Command(prior.channel, prior.revision, request, prior.open, Delivery.Paused, prior.control)
        return tracked { enterStandbyAndStopActive(request, prior) }
    }

    private suspend fun enterStandbyAndStopActive(request: RunRequest, prior: Command) {
        transitionLock.withLock {
            if (!isCurrent(request)) return
            attemptStandby(request)
            if (runtime != null || runner.bindingIdentity != null) {
                stopLocked()
            } else if (prior.request.running) {
                stopService()
            }
        }
    }

    private suspend fun attemptStandby(request: RunRequest) {
        val result = runner.startStandby(::standbyLost)
        synchronized(runLock) {
            if (!isCurrent(request)) return
            standbyRetry = null
            if (result.isFailure) standbyFailed(request)
            else {
                failure = null
                publish()
            }
        }
    }

    private fun standbyLost(owner: Any) {
        host.scope.launch {
            transitionLock.withLock {
                if (runner.stopStandby(owner)) standbyFailed(arbiter.current())
            }
        }
    }

    private fun standbyFailed(request: RunRequest) {
        val retry = synchronized(runLock) {
            if (!isCurrent(request) || currentCommand()?.delivery !is Delivery.Paused) return
            failure = ServiceFailure.Start
            publish()
            if (retries >= 2 || standbyRetry != null) return
            val backoff = if (retries++ == 0) 1_000L else 3_000L
            host.scope.launch(start = CoroutineStart.LAZY) {
                delay(backoff)
                transitionLock.withLock {
                    if (!isCurrent(request)) return@withLock
                    attemptStandby(request)
                }
            }.also { standbyRetry = it }
        }
        retry.start()
    }

    private suspend fun startNatively(request: RunRequest, open: OpenRun, needSetup: Boolean) {
        if (!isCurrent(request)) return abandon(request)
        val state = if (needSetup || sharedState.vpnOptions == null) {
            try {
                settings.restore()
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                host.log("Unable to restore service state: $error")
                return abandon(request)
            }
        } else null
        val options = (state?.shared ?: sharedState).vpnOptions
        if (options == null) {
            host.showToast(MISSING_CONFIG_MESSAGE)
            return abandon(request)
        }
        val pause = synchronized(runLock) {
            if (isCurrent(request) && isSsidExcluded()) {
                pauseForPolicy(requireNotNull(currentCommand())).also { publish() }
            } else null
        }
        if (pause != null) return pause.await()
        start(request, options, StartKind.START, open, state.takeIf { needSetup })
    }

    fun applySharedState(state: SharedState) {
        if (settings.sync(state)) change { if (ssidKnown) planOnDemandLocked() else null }?.start()
    }

    private fun adopt(request: RunRequest, options: VpnOptions?): Boolean = synchronized(runLock) {
        val live = liveRuntime() ?: return false
        if (!isCurrent(request) || options != null && ServiceMode.of(live.options) != ServiceMode.of(options)) return false
        runtime = live.copy(satisfiedBy = request)
        publish()
        true
    }

    private fun commit(candidate: ServiceRuntime): Boolean = synchronized(runLock) {
        (candidate.satisfiedBy === arbiter.current() && runner.holds(candidate.run)).also { accepted ->
            if (accepted) {
                runtime = candidate
                command?.open = ::ordinary
            }
        }
    }

    private suspend fun boot(
        request: RunRequest, options: VpnOptions, kind: StartKind, state: StoredState?,
    ) {
        if (options.enable && !host.isVpnPermissionGranted()) return abandon(request)
        if (state != null && !setupCore(request, state)) return abandon(request)
        runStart(request, options, kind)
    }

    private suspend fun ordinary(
        request: RunRequest, options: VpnOptions, kind: StartKind, state: StoredState?,
    ) {
        if (state != null && !setupCore(request, state)) return abandon(request)
        if (!isCurrent(request)) return abandon(request)
        if (!host.requestPermissions { isCurrent(request) }) return abandon(request)
        startPreparationLock.withLock {
            if (!isCurrent(request)) return@withLock abandon(request)
            if (!prepareVpn(request, ServiceMode.of(options))) {
                if (host.app() == null && isCurrent(request)) host.showToast(VPN_PERMISSION_MESSAGE)
                return@withLock abandon(request, ServiceFailure.VpnPermission)
            }
            runStart(request, options, kind)
        }
    }

    private suspend fun setupCore(request: RunRequest, state: StoredState): Boolean {
        if (!transitionLock.withLock { isCurrent(request) }) return false
        if (!settings.setupCore(state)) return false
        coreReady = true
        return true
    }

    private suspend fun start(
        request: RunRequest,
        options: VpnOptions,
        kind: StartKind,
        open: OpenRun,
        state: StoredState? = null,
    ) = try {
        open(request, options, kind, state)
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        host.log("Unable to process service start request: $error")
        abandon(request, ServiceFailure.Start)
    }

    private suspend fun abandon(request: RunRequest, failure: ServiceFailure? = null) {
        val stopped = settleStopped(request)
        reconcileStopped()
        if (stopped == null) return
        if (failure == ServiceFailure.Start && host.channel() == null) host.showToast(START_FAILED_MESSAGE)
        notifyStopped(stopped, failure)
    }

    private suspend fun runStart(request: RunRequest, options: VpnOptions, kind: StartKind) {
        val started = transitionLock.withLock {
            isCurrent(request) && transitioning(RunState.STARTING) {
                if (runner.bindingIdentity != null && (kind == StartKind.RESTART || runtime?.satisfiedBy == null)) {
                    stopService()
                }
                startRun(request, options) && isCurrent(request)
            }
        }
        if (!started) abandon(request, ServiceFailure.Start)
    }

    private suspend fun startRun(request: RunRequest, options: VpnOptions): Boolean {
        if (!isCurrent(request)) return false
        val startedAt = System.currentTimeMillis()
        val started = runner.start(options, listen = !host.developerBuild, admitted = { isCurrent(request) }) { run ->
            commit(ServiceRuntime(run, options, startedAt, request))
        }
        if (started) runner.stopStandby() else dropRuntime()
        return started
    }

    private fun dropRuntime() = synchronized(runLock) {
        runtime = null
        publish()
    }

    // Always-on can start the service before the engine takes its offer or binds.
    private fun Command?.retirement(stop: RunRequest): Deferred<Boolean> {
        if (this != null && request.running && delivery !is Delivery.Submitted &&
            runtime == null && runner.bindingIdentity == null
        ) {
            return submit {
                reconcileStopped()
                isCurrent(stop)
            }
        }
        return host.scope.async(start = CoroutineStart.LAZY) {
            reconcileStopped(unbound = false)
            isCurrent(stop)
        }
    }

    private suspend fun reconcileStopped(unbound: Boolean = true) = transitionLock.withLock {
        if (runtime?.satisfiedBy != null) return@withLock
        if (runtime != null || runner.bindingIdentity != null) {
            stopLocked()
        } else if (unbound && synchronized(runLock) { currentCommand()?.delivery !is Delivery.Submitted }) {
            stopService()
        }
        val keepStandby = synchronized(runLock) {
            isRunRequested || currentCommand()?.delivery is Delivery.Paused
        }
        if (!keepStandby) runner.stopStandby()
    }

    private suspend fun stopLocked() = transitioning(RunState.STOPPING) { stopService() }

    private suspend fun stopService() {
        try {
            runner.retire()
        } catch (error: CancellationException) {
            throw error
        } catch (error: Exception) {
            host.log("Unable to stop service: $error")
        }
        dropRuntime()
    }

    private inline fun <T> transitioning(state: RunState, block: () -> T): T {
        synchronized(runLock) {
            transition = state
            publish()
        }
        try {
            return block()
        } finally {
            synchronized(runLock) {
                transition = null
                publish()
            }
        }
    }

    data class Observation(
        val seq: Long,
        val intent: Long,
        val wanted: Boolean,
        val paused: Boolean,
        val settled: Boolean,
        val run: RunId?,
        val actual: RunObservation?,
        val owner: Int?,
        val failure: String?,
        val failedOperation: Int?,
        val failedControl: Int?,
        val failureMessage: String?,
    )

    fun refresh() = synchronized(runLock) { publish() }

    fun fresh(value: Observation): Boolean = synchronized(runLock) {
        if (value !== publications.value) return false
        if (value.run != liveRuntime()?.run) {
            publish()
            return false
        }
        true
    }

    fun stopReport(channel: ServiceChannel, current: () -> Boolean): Pair<Int, Int>? =
        synchronized(runLock) {
            val cmd = command ?: return null
            if (!current() || !attached(channel) || cmd.channel !== channel) return null
            (cmd.revision ?: return null) to (cmd.control ?: return null)
        }

    private fun publish() = synchronized(runLock) {
        val current = arbiter.current()
        val live = liveRuntime()
        val state = transition ?: when {
            live?.satisfiedBy === current -> RunState.STARTED
            current.running -> RunState.STARTING
            runtime == null -> RunState.STOPPED
            else -> RunState.STOPPING
        }
        val active = currentCommand()
        val paused = !current.running && active?.delivery is Delivery.Paused
        val owner = active?.takeIf { it.delivery != Delivery.Offered && it.channel != null }?.control
        val idle = state == RunState.STOPPED && runtime == null && transition == null &&
            runner.bindingIdentity == null && outstanding == 0
        val problem = failure?.takeIf { paused || command?.channel != null }
        publications.value = Observation(
            ++sequence, intent, current.running || paused, paused,
            state == RunState.STARTED || idle && !(paused && problem != null), live?.run, live?.observation, owner,
            problem?.code, problem?.let { command?.revision }, problem?.let { command?.control },
            (problem as? ServiceFailure.Tun)?.message,
        )
        mutableRunState.value = state
        mutableTileState.value = when {
            transition != null -> TileState.UNAVAILABLE
            runtime == null -> if (paused) TileState.ACTIVE else TileState.INACTIVE
            current.running -> TileState.ACTIVE
            else -> TileState.UNAVAILABLE
        }
    }

    private suspend fun prepareVpn(request: RunRequest, mode: ServiceMode): Boolean =
        mode == ServiceMode.PROXY || host.prepareVpn { consent ->
            synchronized(runLock) {
                isCurrent(request).also { if (it) pendingConsent = consent }
            }
        }

    private fun replace(running: Boolean): RunRequest {
        standbyRetry?.cancel()
        standbyRetry = null
        retries = 0
        pausedRun = runtime?.takeIf { !running && it.satisfiedBy === arbiter.current() }?.run
        if (!running) runtime = runtime?.copy(satisfiedBy = null)
        failure = null
        intent++
        return arbiter.request(running).also { runner.withdrawStart() }
    }

    private inline fun <T> change(take: () -> T): T {
        val (request, withdrawn) = synchronized(runLock) {
            val previous = arbiter.current()
            val request = take()
            if (arbiter.isCurrent(previous)) {
                publish()
                return request
            }
            val withdrawn = pendingConsent?.takeIf { it.withdraw() }
            pendingConsent = null
            publish()
            request to withdrawn
        }
        withdrawn?.refuse()
        return request
    }

    private fun settleStopped(request: RunRequest?): RunRequest? = synchronized(runLock) {
        val stopped = if (request != null && isCurrent(request)) replace(false) else null
        publish()
        stopped
    }

    private fun notifyStopped(stopped: RunRequest, failure: ServiceFailure? = null) {
        val unpublished = synchronized(runLock) {
            if (failure == null || !isCurrent(stopped)) return@synchronized null
            this.failure = failure
            publish()
            failure.takeIf { publications.value?.failure == null }
        }
        if (unpublished is ServiceFailure.Tun) host.showToast(unpublished.message)
        host.notifyStopped { isCurrent(stopped) }
    }

    private fun isCurrent(request: RunRequest): Boolean = arbiter.isCurrent(request)
}
