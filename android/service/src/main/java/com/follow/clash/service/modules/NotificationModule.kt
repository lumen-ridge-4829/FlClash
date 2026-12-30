package com.follow.clash.service.modules

import android.app.Notification.FOREGROUND_SERVICE_IMMEDIATE
import android.app.Service
import android.content.Intent
import android.os.Build
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.content.getSystemService
import com.follow.clash.common.Components
import com.follow.clash.common.GlobalState
import com.follow.clash.common.QuickAction
import com.follow.clash.common.quickIntent
import com.follow.clash.common.receiveBroadcastFlow
import com.follow.clash.common.toPendingIntent
import com.follow.clash.service.R
import com.follow.clash.service.ServiceConfig
import com.follow.clash.service.idleSpeedText
import com.follow.clash.service.serviceNotification
import com.follow.clash.service.speedTexts
import com.follow.clash.service.models.NotificationParams
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.launch

private val runningNotification = serviceNotification(GlobalState.NOTIFICATION_ID)

private data class ExtendedNotificationParams(
    val title: String,
    val stopText: String,
    val showStopAction: Boolean,
    val contentText: String,
)

private fun NotificationParams.extended(speedText: String) = ExtendedNotificationParams(
    title,
    stopText,
    showStopAction,
    speedText,
)

@OptIn(ExperimentalCoroutinesApi::class)
internal class NotificationModule(
    private val service: Service,
    private val scope: CoroutineScope,
) : ServiceModule {
    private var notification: AutoCloseable? = null

    override fun start() {
        val run = runningNotification.start(service) {
            buildNotification(ServiceConfig.notificationParams.value.extended(idleSpeedText))
        }
        notification = run
        scope.launch {
            run.observe {
                // Some ROMs drop updates behind the keyguard. SystemUI sends USER_PRESENT,
                // so the receiver must be exported. All three broadcasts are protected.
                service.receiveBroadcastFlow(exported = true) {
                    addAction(Intent.ACTION_SCREEN_ON)
                    addAction(Intent.ACTION_SCREEN_OFF)
                    addAction(Intent.ACTION_USER_PRESENT)
                }.map { intent ->
                    intent.action != Intent.ACTION_SCREEN_OFF
                }.onStart {
                    emit(isScreenOn())
                }.collectLatest { screenOn ->
                    if (!screenOn) return@collectLatest
                    val params = ServiceConfig.notificationParams
                    params.map { it.onlyStatisticsProxy }
                        .distinctUntilChanged()
                        .flatMapLatest(::speedTexts)
                        .combine(params) { speedText, current -> current.extended(speedText) }
                        .distinctUntilChanged()
                        .collect { params -> run.update { buildNotification(params) } }
                }
            }
        }
    }

    private fun isScreenOn() =
        service.getSystemService<PowerManager>()?.isInteractive ?: true

    private val notificationBuilder: NotificationCompat.Builder by lazy {
        val intent = Intent().setComponent(Components.mainActivity)

        NotificationCompat.Builder(
            service,
            GlobalState.NOTIFICATION_CHANNEL,
        ).apply {
            setSmallIcon(R.drawable.ic_service)
            setContentTitle("FlClash")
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

    private fun buildNotification(params: ExtendedNotificationParams) =
        with(notificationBuilder) {
            setContentTitle(params.title)
            setContentText(params.contentText)
            clearActions()
            if (params.showStopAction) {
                addAction(0, params.stopText, stopIntent)
            }
            build()
        }

    override fun stop() {
        notification?.close()
        notification = null
    }
}
