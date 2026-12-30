package com.follow.clash.plugins

import com.follow.clash.common.Components
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

internal class AppLinks {
    fun interface Receiver {
        fun push(link: String, rejected: () -> Unit)
    }

    private val pending = mutableListOf<String>()
    private var receiver: Receiver? = null
    private var taken = false

    fun attach(target: Receiver) {
        receiver = target
        taken = false
    }

    fun detach(target: Receiver) {
        if (receiver === target) receiver = null
    }

    fun take(target: Receiver): List<String> {
        if (receiver !== target) return emptyList()
        taken = true
        return pending.toList().also { pending.clear() }
    }

    fun deliver(link: String) {
        val target = receiver
        if (target == null || !taken) {
            pending.add(link)
            return
        }
        target.push(link) {
            if (receiver === target) pending.add(link) else deliver(link)
        }
    }
}

internal class LinkPlugin(private val links: AppLinks) :
    FlutterPlugin, MethodChannel.MethodCallHandler, AppLinks.Receiver {
    private lateinit var channel: MethodChannel

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "${Components.PACKAGE_NAME}/link")
        channel.setMethodCallHandler(this)
        links.attach(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        links.detach(this)
        channel.setMethodCallHandler(null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "takeLinks" -> result.success(links.take(this))
            else -> result.notImplemented()
        }
    }

    override fun push(link: String, rejected: () -> Unit) {
        channel.invokeMethod("link", link, object : MethodChannel.Result {
            override fun success(result: Any?) {}

            override fun error(code: String, message: String?, details: Any?) = rejected()

            override fun notImplemented() = rejected()
        })
    }
}
