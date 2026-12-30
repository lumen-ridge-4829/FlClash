package androidx.core.content

import android.net.ConnectivityManager

inline fun <reified T> ConnectivityManager.getSystemService(): T? = this as? T ?: wifi as? T

object ContextCompat {
    fun checkSelfPermission(context: ConnectivityManager, permission: String): Int {
        context.beforeCall("checkSelfPermission")
        return if (context.locationGranted) 0 else -1
    }
}
