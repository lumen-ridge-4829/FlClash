package com.follow.clash

import android.content.Intent
import android.service.quicksettings.TileService.ACTION_QS_TILE_PREFERENCES
import com.follow.clash.plugins.AppLinks
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class OpenAppRouteTest {
    private val links = AppLinks()
    private val received = mutableListOf<String>()
    private val receiver = AppLinks.Receiver { link, _ -> received.add(link) }
    private val first = "clash://install-config?url=https://example.com/one"
    private val second = "flclash://install-config?url=https://example.com/two"

    @Test
    fun coldLaunchAndEarlyLinksWaitForTheFirstDartListener() {
        var taskExists = false
        val route = OpenAppRoute(links::deliver, { taskExists }) {
            taskExists = true
            links.attach(receiver)
        }
        route.open(Intent.ACTION_VIEW, 0, "clash", "install-config", first)
        route.open(Intent.ACTION_VIEW, 0, "flclash", "install-config", second)
        assertTrue(received.isEmpty())
        assertEquals(listOf(first, second), links.take(receiver))
        assertTrue(links.take(receiver).isEmpty())
    }

    @Test
    fun warmLinksRestoreTheTaskWithoutStartingAnotherFlutterActivity() {
        links.attach(receiver)
        links.take(receiver)
        var restored = 0
        val route = OpenAppRoute(
            deliverLink = links::deliver,
            restoreTask = {
                restored++
                true
            },
            launchTask = { error("unexpected launch") },
        )
        val link = "clashmeta://install-config?url=https://example.com/three"
        route.open(Intent.ACTION_VIEW, Intent.FLAG_ACTIVITY_NEW_TASK, "clashmeta", "install-config", link)
        route.open(Intent.ACTION_VIEW, 0, "clashmeta", "install-config", link)
        route.open(ACTION_QS_TILE_PREFERENCES, 0, null, null, null)
        assertEquals(3, restored)
        assertEquals(listOf(link, link), received)
        assertTrue(links.take(receiver).isEmpty())
    }

    @Test
    fun historyInvalidViewsAndUnrelatedActionsNeitherOpenNorDeliver() {
        val route = OpenAppRoute(
            deliverLink = { error("unexpected link") },
            restoreTask = { error("unexpected restore") },
            launchTask = { error("unexpected launch") },
        )
        route.open(
            Intent.ACTION_VIEW,
            Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY,
            "clash",
            "install-config",
            first,
        )
        route.open(Intent.ACTION_VIEW, 0, "https", "install-config", "https://install-config")
        route.open(Intent.ACTION_VIEW, 0, "clash", "other", "clash://other")
        route.open(Intent.ACTION_VIEW, 0, null, null, null)
        route.open(Intent.ACTION_MAIN, 0, null, null, null)
        route.open("com.example.action.TOGGLE", 0, null, null, null)
    }

    @Test
    fun aReplacedEngineCannotConsumeLinksOrDetachItsSuccessor() {
        val old = AppLinks.Receiver { _, _ -> error("stale receiver") }
        links.attach(old)
        links.take(old)
        links.attach(receiver)
        links.deliver(first)
        assertTrue(links.take(old).isEmpty())
        links.detach(old)
        assertEquals(listOf(first), links.take(receiver))
        links.deliver(second)
        assertEquals(listOf(second), received)
        links.detach(receiver)
        links.deliver(first)
        assertEquals(listOf(second), received)
        links.attach(receiver)
        assertEquals(listOf(first), links.take(receiver))
    }

    @Test
    fun aRejectedPushWaitsForDartOrReachesTheReplacementListener() {
        lateinit var reject: () -> Unit
        val old = AppLinks.Receiver { _, rejected -> reject = rejected }
        links.attach(old)
        links.take(old)
        links.deliver(first)
        reject()
        assertEquals(listOf(first), links.take(old))
        links.deliver(second)
        links.detach(old)
        links.attach(receiver)
        links.take(receiver)
        reject()
        assertEquals(listOf(second), received)
        assertTrue(links.take(receiver).isEmpty())
    }
}
