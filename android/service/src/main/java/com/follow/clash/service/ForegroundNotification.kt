package com.follow.clash.service

import android.annotation.SuppressLint
import android.app.Notification
import android.app.NotificationManager
import android.app.Service
import android.os.SystemClock
import com.follow.clash.common.GlobalState
import com.follow.clash.common.ensureNotificationChannel
import com.follow.clash.common.startForeground
import kotlinx.coroutines.CancellationException

@SuppressLint("MissingPermission")
internal fun serviceNotification(id: Int) = ForegroundNotification<Service, Notification>(
    id = id,
    promote = { service, notificationId, notification ->
        service.ensureNotificationChannel()
        service.startForeground(notification, notificationId)
    },
    notify = { service, notificationId, notification ->
        checkNotNull(service.getSystemService(NotificationManager::class.java))
            .notify(notificationId, notification)
    },
    remove = { service -> service.stopForeground(Service.STOP_FOREGROUND_REMOVE) },
    now = SystemClock::elapsedRealtime,
    log = GlobalState::log,
)

internal class ForegroundNotification<S, N>(
    private val id: Int,
    private val promote: (S, Int, N) -> Unit,
    private val notify: (S, Int, N) -> Unit,
    private val remove: (S) -> Unit,
    private val now: () -> Long,
    private val log: (String) -> Unit,
) {
    private var current: Run? = null
    private var nextLogAt = 0L

    @Synchronized
    fun start(service: S, build: () -> N): Run {
        promote(service, id, build())
        return Run(service).also { current = it }
    }

    inner class Run(private val service: S) : AutoCloseable {
        suspend fun observe(collect: suspend () -> Unit) {
            try {
                collect()
            } catch (error: CancellationException) {
                throw error
            } catch (error: RuntimeException) {
                synchronized(this@ForegroundNotification) {
                    if (current === this) report(error)
                }
            }
        }

        private fun report(error: RuntimeException) {
            val time = now()
            if (time < nextLogAt) return
            nextLogAt = time + 60_000L
            log("Unable to update notification $id: ${error.javaClass.simpleName}")
        }

        fun update(build: () -> N) = synchronized(this@ForegroundNotification) {
            if (current !== this) return@synchronized
            try {
                notify(service, id, build())
            } catch (error: CancellationException) {
                throw error
            } catch (error: RuntimeException) {
                report(error)
            }
        }

        override fun close() = synchronized(this@ForegroundNotification) {
            if (current !== this) return@synchronized
            current = null
            remove(service)
        }
    }
}
