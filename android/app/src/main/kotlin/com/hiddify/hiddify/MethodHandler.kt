package com.hiddify.hiddify

import android.content.Context
import android.util.Log
import com.hiddify.hiddify.bg.BoxService
import com.hiddify.hiddify.bg.KaserLanProxy
//import com.hiddify.hiddify.bg.BoxService.Companion.workingDir
import com.hiddify.hiddify.constant.Status
import com.hiddify.hiddify.utils.DeviceMemory
import com.hiddify.hiddify.utils.answer
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

import com.hiddify.core.libbox.Libbox
import com.hiddify.core.mobile.Mobile
import com.hiddify.core.mobile.SetupOptions
import com.hiddify.hiddify.bg.Bugs
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MethodHandler(private val scope: CoroutineScope) : FlutterPlugin,
    MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var lanProxyChannel: MethodChannel? = null
    private var lanProxyEventChannel: EventChannel? = null
    private var appContext: Context? = null

    companion object {
        const val TAG = "A/MethodHandler"
        const val channelName = "com.hiddify.app/method"
        const val lanProxyChannelName = "kaser.vpn/lan_proxy"
        const val lanProxyEventChannelName = "kaser.vpn/lan_proxy/events"

        enum class Trigger(val method: String) {
            Setup("setup"),
            Start("start"),
            Stop("stop"),
            Restart("restart"),
            GetGrpcServerPublicKey("get_grpc_server_public_key"),
            NotifyManualSwitch("notify_manual_switch"),

        }
    }

    override fun onAttachedToEngine(flutterPluginBinding: FlutterPlugin.FlutterPluginBinding) {
        appContext = flutterPluginBinding.applicationContext
        channel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            channelName,
        )
        channel!!.setMethodCallHandler(this)

        lanProxyChannel = MethodChannel(
            flutterPluginBinding.binaryMessenger,
            lanProxyChannelName,
        ).apply {
            setMethodCallHandler { call, result -> handleLanProxyCall(call, result) }
        }
        lanProxyEventChannel = EventChannel(
            flutterPluginBinding.binaryMessenger,
            lanProxyEventChannelName,
        ).apply {
            setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    KaserLanProxy.setEventSink(events)
                }

                override fun onCancel(arguments: Any?) {
                    KaserLanProxy.setEventSink(null)
                }
            })
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        lanProxyChannel?.setMethodCallHandler(null)
        lanProxyEventChannel?.setStreamHandler(null)
        KaserLanProxy.setEventSink(null)
        appContext = null
    }

    private fun handleLanProxyCall(call: MethodCall, result: MethodChannel.Result) {
        val ctx = appContext ?: Application.application
        scope.launch {
            result.answer(call.method) {
                withContext(Dispatchers.IO) {
                    when (call.method) {
                        "start" -> {
                            val port = call.argument<Number>("port")?.toInt()
                            val mixedPort = call.argument<Number>("mixedPort")?.toInt()
                            KaserLanProxy.start(ctx, requestedPort = port, requestedMixedPort = mixedPort)
                        }
                        "stop" -> KaserLanProxy.stop(ctx, persistDisabled = true)
                        "setPort" -> {
                            val port = call.argument<Number>("port")?.toInt() ?: KaserLanProxy.DEFAULT_PORT
                            val mixedPort = call.argument<Number>("mixedPort")?.toInt()
                            KaserLanProxy.setPort(ctx, port = port, mixedPort = mixedPort)
                        }
                        "setMixedPort" -> {
                            val mixedPort = call.argument<Number>("mixedPort")?.toInt()
                                ?: KaserLanProxy.DEFAULT_MIXED_PORT
                            KaserLanProxy.setMixedPort(mixedPort)
                            true
                        }
                        "resetStats" -> {
                            KaserLanProxy.resetStats()
                            true
                        }
                        "getStatus" -> KaserLanProxy.getStatus(ctx)
                        else -> null
                    }
                }
            }
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            Trigger.NotifyManualSwitch.method -> {
                val durationMs = call.argument<Number>("durationMs")?.toLong() ?: 20_000L
                BoxService.pauseWatchdog(durationMs.coerceIn(0L, 60_000L))
                result.success(true)
            }

            Trigger.GetGrpcServerPublicKey.method -> {
                GlobalScope.launch {
                    result.answer(call.method) { Mobile.getServerPublicKey() }
                }
            }

            Trigger.Setup.method -> {
                GlobalScope.launch {
                    result.answer(call.method) {
                        val args = call.arguments as Map<*, *>
                        Settings.baseDir = args["baseDir"] as String
                        Settings.workingDir = args["workingDir"] as String
                        Settings.tempDir = args["tempDir"] as String
                        Settings.debugMode = args["debug"] as Boolean? ?: false
                        val mode = args["mode"] as Int
                        val grpcPort = args["grpcPort"] as Int
                        Log.d("debugmode","${Settings.debugMode}")
                        Mobile.setup(
                            SetupOptions().also {
                                it.basePath = Settings.baseDir
                                it.workingDir = Settings.workingDir
                                it.tempDir = Settings.tempDir
                                it.fixAndroidStack = Bugs.fixAndroidStack
                                it.mode=mode.toLong()
                                it.listen= "127.0.0.1:" + grpcPort
                                it.secret=""
                                it.debug = Settings.debugMode
                                DeviceMemory.applyTo(it)
                            }, BoxService.activePlatformInterface)

//                            Libbox.setup(Settings.baseDir, Settings.workingDir, Settings.tempDir, false)
                        Libbox.redirectStderr(File(Settings.workingDir, "stderr2.log").path)
                        ""
                    }
                }
            }


            Trigger.Start.method -> {
                scope.launch {
                    result.answer(call.method) {
                        val args = call.arguments as Map<*, *>
                        Settings.activeConfigPath = args["path"] as String? ?: ""
                        Settings.activeProfileName = args["name"] as String? ?: ""
                        Settings.debugMode = args["debug"] as Boolean? ?: false
                        Settings.grpcServiceModePort = args["grpcPort"] as Int

                        val mainActivity = MainActivity.instance
                        // Quick disconnect→connect used to call start while status was still
                        // Stopping; onStartCommand then no-ops and Mobile.setup races close.
                        suspend fun awaitStatus(target: Status, maxTries: Int = 50): Boolean {
                            var i = 0
                            while (mainActivity.serviceStatus.value != target && i < maxTries) {
                                delay(200)
                                i++
                            }
                            return mainActivity.serviceStatus.value == target
                        }
                        when (val current = mainActivity.serviceStatus.value) {
                            Status.Stopping, Status.Starting -> {
                                Log.i(TAG, "waiting for service to settle before start: $current")
                                awaitStatus(Status.Stopped)
                            }
                            Status.Started -> {
                                Log.i(TAG, "stopping running service before start")
                                BoxService.stop()
                                awaitStatus(Status.Stopped)
                            }
                            Status.Stopped, null -> {}
                        }

                        // Answers after the permission dialogs, so the caller's wait for the
                        // service starts only once it can start.
                        mainActivity.startService()
                    }
                }
            }

            Trigger.Stop.method -> {
                scope.launch {
                    result.answer(call.method) {
                        val mainActivity = MainActivity.instance
                        when (mainActivity.serviceStatus.value) {
                            Status.Stopped, null -> Log.w(TAG, "service is not running")
                            Status.Stopping -> {
                                Log.i(TAG, "stop already in progress, waiting")
                                var i = 0
                                while (mainActivity.serviceStatus.value == Status.Stopping && i < 50) {
                                    delay(200)
                                    i++
                                }
                            }
                            else -> {
                                BoxService.stop()
                                var i = 0
                                while (mainActivity.serviceStatus.value != Status.Stopped && i < 50) {
                                    delay(200)
                                    i++
                                }
                            }
                        }
                        true
                    }
                }
            }

//            Trigger.Restart.method -> {
//                scope.launch(Dispatchers.IO) {
//                    result.runCatching {
//                        val args = call.arguments as Map<*, *>
//                        Settings.activeConfigPath = args["path"] as String? ?: ""
//                        Settings.activeProfileName = args["name"] as String? ?: ""
//                        val mainActivity = MainActivity.instance
//                        val started = mainActivity.serviceStatus.value == Status.Started
//                        if (!started) return@launch success(true)
//                        val restart = Settings.rebuildServiceMode()
//                        if (restart) {
//                            mainActivity.reconnect()
//                            BoxService.stop()
//                            delay(1000L)
//                            mainActivity.startService()
//                            return@launch success(true)
//                        }
//                        runCatching {
//                            Libbox.newStandaloneCommandClient().serviceReload()
//                            success(true)
//                        }.onFailure {
//                            error(it)
//                        }
//                    }
//                }
//            }

            else -> result.notImplemented()
        }
    }
}

