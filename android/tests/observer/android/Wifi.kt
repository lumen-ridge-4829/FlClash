package android.net.wifi

class WifiInfo(val ssid: String?)

class WifiManager(private val onRead: () -> Unit) {
    companion object {
        const val UNKNOWN_SSID = "<unknown ssid>"
    }

    var connectionInfo: WifiInfo? = null
        get() {
            onRead()
            return field
        }
}
