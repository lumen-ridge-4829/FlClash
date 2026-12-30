package com.follow.clash

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.os.Bundle
import android.service.quicksettings.TileService.ACTION_QS_TILE_PREFERENCES
import com.follow.clash.common.Components
import com.follow.clash.common.mainIntent

class OpenAppActivity : Activity() {
    private val route = OpenAppRoute(appLinks::deliver, ::restoreTask) { startActivity(mainIntent) }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) open(intent)
        finish()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        open(intent)
    }

    private fun open(intent: Intent) {
        val data = intent.data
        route.open(intent.action, intent.flags, data?.scheme, data?.host, data?.toString())
    }

    private fun restoreTask(): Boolean {
        val manager = getSystemService(ActivityManager::class.java) ?: return false
        return manager.appTasks.any { task ->
            try {
                if (task.taskInfo?.baseIntent?.component != Components.mainActivity) return@any false
                task.moveToFront()
                true
            } catch (_: IllegalArgumentException) {
                // A task can disappear between the snapshot and moveToFront.
                false
            }
        }
    }
}

internal class OpenAppRoute(
    private val deliverLink: (String) -> Unit,
    private val restoreTask: () -> Boolean,
    private val launchTask: () -> Unit,
) {
    fun open(action: String?, flags: Int, scheme: String?, host: String?, link: String?) {
        if (flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0) return
        when (action) {
            Intent.ACTION_VIEW -> {
                if (scheme != "clash" && scheme != "clashmeta" && scheme != "flclash") return
                if (!host.equals("install-config", ignoreCase = true) || link == null) return
                deliverLink(link)
            }

            ACTION_QS_TILE_PREFERENCES -> Unit
            else -> return
        }
        if (!restoreTask()) launchTask()
    }
}
