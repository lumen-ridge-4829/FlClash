package com.follow.clash

import com.follow.clash.core.CoreCallException
import com.follow.clash.models.SharedState
import com.follow.clash.models.StoredState
import com.follow.clash.service.models.NotificationParams
import com.google.gson.Gson
import kotlinx.coroutines.CancellationException

internal class ServiceSettings(private val host: ServiceStateHost) {
    @Volatile
    var current = SharedState()
        private set
    private var synced = false

    fun hydrateStoredPolicy() {
        if (host.developerBuild) return
        val stored = runCatching { host.loadStoredState().shared }.getOrNull() ?: return
        synchronized(this) {
            if (synced) return
            if (current.excludeSSIDs.isEmpty() && stored.excludeSSIDs.isNotEmpty()) {
                publish(current.copy(excludeSSIDs = stored.excludeSSIDs, suspendedText = stored.suspendedText))
            }
            host.updateExcludeSsids(current.excludeSSIDs)
        }
    }

    @Synchronized
    fun sync(incoming: SharedState): Boolean {
        val state = effective(incoming)
        val changed = current.excludeSSIDs != state.excludeSSIDs
        synced = true
        publish(state)
        if (!host.developerBuild) host.updateExcludeSsids(state.excludeSSIDs)
        return changed
    }

    fun restore(): StoredState {
        val stored = host.loadStoredState()
        return synchronized(this) {
            // Preferences can lag a sync by a second.
            publish(if (synced) current else effective(stored.shared))
            stored.copy(shared = current)
        }
    }

    private fun effective(state: SharedState) = if (host.developerBuild) state.copy(
        excludeSSIDs = emptyList(),
        vpnOptions = state.vpnOptions?.copy(enable = false, systemProxy = false),
        externalController = "",
    ) else state

    private fun publish(state: SharedState) {
        current = state
        host.updateNotificationParams(notificationParams(state))
        host.updateMitm(state.mitm)
    }

    suspend fun setupCore(state: StoredState): Boolean {
        host.showToast(state.shared.startTip)
        return host.quickSetup(
            initParams(host.homeDirPath, host.sdkInt),
            Gson().toJson(replayOf(state, host.platformSecrets())),
        ).fold(
            onSuccess = { true },
            onFailure = { error ->
                if (error is CancellationException) throw error
                host.log("Unable to set up core: $error")
                val missing = (error as? CoreCallException)?.nothingSaved == true
                val message = error.message?.takeIf { it.isNotBlank() } ?: INVALID_CONFIG_MESSAGE
                host.showToast(if (missing) MISSING_CONFIG_MESSAGE else message)
                false
            },
        )
    }

    internal companion object {
        /** The `core.init` params of the Core protocol; the key spelling is its contract. */
        fun initParams(homeDirPath: String, sdkInt: Int): String = Gson().toJson(
            mapOf(
                "home" to homeDirPath,
                "sdkInt" to sdkInt,
            ),
        )

        fun notificationParams(state: SharedState): NotificationParams = NotificationParams(
            title = state.currentProfileName,
            stopText = state.stopText,
            onlyStatisticsProxy = state.onlyStatisticsProxy,
            showStopAction = state.showStopAction,
            suspendedText = state.suspendedText,
        )
    }
}
