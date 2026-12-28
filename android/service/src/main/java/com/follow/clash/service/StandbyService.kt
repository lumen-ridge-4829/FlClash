package com.follow.clash.service

import android.app.Notification.FOREGROUND_SERVICE_IMMEDIATE
import android.app.Service
import android.content.Intent
import android.os.Binder
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import com.follow.clash.common.Components
import com.follow.clash.common.GlobalState
import com.follow.clash.common.QuickAction
import com.follow.clash.common.R as CommonR
import com.follow.clash.common.ensureNotificationChannel
import com.follow.clash.common.quickIntent
import com.follow.clash.common.startForeground
import com.follow.clash.common.toPendingIntent
import com.follow.clash.service.models.NotificationParams
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

private data class StandbyNotification(
    val title: String,
    val stopText: String,
    val showStopAction: Boolean,
    val suspendedText: String,
)

private fun NotificationParams.standby() = StandbyNotification(
    title,
    stopText,
    showStopAction,
    suspendedText,
)

class StandbyService : Service() {
    private val binder = LocalBinder()
    private var scope: CoroutineScope? = null

    inner class LocalBinder : Binder() {
        val service: StandbyService
            get() = this@StandbyService
    }

    override fun onBind(intent: Intent): IBinder = binder

    override fun onDestroy() {
        scope?.cancel()
        scope = null
        super.onDestroy()
    }

    private val notificationBuilder: NotificationCompat.Builder by lazy {
        val intent = Intent().setComponent(Components.mainActivity)
        NotificationCompat.Builder(this, GlobalState.NOTIFICATION_CHANNEL).apply {
            setSmallIcon(R.drawable.ic_service)
            setContentIntent(intent.toPendingIntent)
            setPriority(NotificationCompat.PRIORITY_LOW)
            setCategory(NotificationCompat.CATEGORY_SERVICE)
            setOngoing(true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                foregroundServiceBehavior = FOREGROUND_SERVICE_IMMEDIATE
            }
            setShowWhen(true)
            setOnlyAlertOnce(true)
        }
    }

    private val stopIntent by lazy { QuickAction.STOP.quickIntent.toPendingIntent }

    fun startStandby() {
        ensureNotificationChannel()
        postNotification(ServiceConfig.notificationParams.value.standby())
        scope?.cancel()
        scope = CoroutineScope(SupervisorJob() + Dispatchers.Default).also { activeScope ->
            activeScope.launch {
                ServiceConfig.notificationParams
                    .map(NotificationParams::standby)
                    .distinctUntilChanged()
                    .drop(1)
                    .collect(::postNotification)
            }
        }
    }

    @Suppress("DEPRECATION")
    fun stopStandby() {
        scope?.cancel()
        scope = null
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            stopForeground(true)
        }
        stopSelf()
    }

    private fun postNotification(params: StandbyNotification) {
        val title = params.title.ifBlank { getString(CommonR.string.app_name) }
        val notification = with(notificationBuilder) {
            setContentTitle(title)
            setContentText(params.suspendedText)
            clearActions()
            if (params.showStopAction) {
                addAction(0, params.stopText, stopIntent)
            }
            build()
        }
        startForeground(notification, GlobalState.STANDBY_NOTIFICATION_ID)
    }
}
