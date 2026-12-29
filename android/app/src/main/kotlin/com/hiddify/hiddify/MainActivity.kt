package com.hiddify.hiddify

import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.Manifest
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.util.Log
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import androidx.lifecycle.MutableLiveData
import androidx.lifecycle.lifecycleScope
import com.hiddify.hiddify.bg.BoxService
import com.hiddify.hiddify.bg.ServiceConnection
import com.hiddify.hiddify.bg.ServiceNotification
import com.hiddify.hiddify.constant.Alert
import com.hiddify.hiddify.constant.ServiceMode
import com.hiddify.hiddify.constant.Status
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.LinkedList


class MainActivity : FlutterFragmentActivity(), ServiceConnection.Callback {
    companion object {
        private const val TAG = "ANDROID/MyActivity"
        lateinit var instance: MainActivity

        const val VPN_PERMISSION_REQUEST_CODE = 1001
        const val NOTIFICATION_PERMISSION_REQUEST_CODE = 1010

        // SHA-256 of the Kaser VPN release signing certificate
        private const val EXPECTED_CERT_SHA256 =
            "E3011F11498D3CD5A22B0BEDD6BBDA25C6745910E81EF69FB26996D05F118E0F"
    }

    private val connection = ServiceConnection(this, this)
    private var kaserSystemChannel: io.flutter.plugin.common.MethodChannel? = null
    private var kaserNetCallback: ConnectivityManager.NetworkCallback? = null

    val logList = LinkedList<String>()
    var logCallback: ((Boolean) -> Unit)? = null
    val serviceStatus = MutableLiveData(Status.Stopped)
    val serviceAlerts = MutableLiveData<ServiceEvent?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        Application.initialize(this)
        super.onCreate(savedInstanceState)
        // Kaser VPN: only the official release signature runs; a re-signed clone exits
        if (!isReleaseSignature()) {
            finishAffinity()
            return
        }
        // Android 15 draws apps targeting SDK 35 edge-to-edge; this does the same on older
        // versions, with transparent bars the Flutter UI draws behind. After super, which
        // tints the status bar for its own fullscreen look.
        enableEdgeToEdge()
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Kaser VPN: Flutter blocks screenshots per screen (config contents only)
        io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "kaser.vpn/secure",
        ).setMethodCallHandler { call, result ->
            if (call.method == "setSecure") {
                val secure = call.argument<Boolean>("secure") ?: false
                runOnUiThread {
                    if (secure) {
                        window.addFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                    } else {
                        window.clearFlags(android.view.WindowManager.LayoutParams.FLAG_SECURE)
                    }
                }
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
        io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "kaser.vpn/notify",
        ).setMethodCallHandler { call, result ->
            if (call.method == "showNotice") {
                val id = (call.argument<Number>("id")?.toLong() ?: System.currentTimeMillis())
                val title = call.argument<String>("title").orEmpty()
                val body = call.argument<String>("body").orEmpty()
                val url = call.argument<String>("url").orEmpty()
                showAnnouncementNotification(id, title, body, url)
                result.success(null)
            } else {
                result.notImplemented()
            }
        }
        kaserSystemChannel = io.flutter.plugin.common.MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "kaser.vpn/system",
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "openVpnSettings" -> {
                        runCatching {
                            startActivity(
                                Intent(android.provider.Settings.ACTION_VPN_SETTINGS)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            )
                        }
                        result.success(null)
                    }
                    "requestIgnoreBatteryOptimization" -> {
                        @SuppressLint("BatteryLife")
                        val opened = runCatching {
                            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                startActivity(
                                    Intent(
                                        android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                                        Uri.parse("package:$packageName"),
                                    ).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                )
                            }
                            true
                        }.getOrElse {
                            runCatching {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                                    startActivity(
                                        Intent(android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS)
                                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                    )
                                }
                            }
                            false
                        }
                        result.success(opened)
                    }
                    "reload_ssh_injector" -> {
                        Thread {
                            runCatching {
                                com.hiddify.hiddify.bg.BoxService.reloadSshInjector()
                            }
                        }.start()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
        registerKaserNetworkCallback()
        instance = this
        reconnect()
        flutterEngine.plugins.add(MethodHandler(lifecycleScope))
        flutterEngine.plugins.add(PlatformSettingsHandler())
        flutterEngine.plugins.add(EventHandler())
        flutterEngine.plugins.add(LogHandler())
//        flutterEngine.plugins.add(GroupsChannel(lifecycleScope))
//        flutterEngine.plugins.add(ActiveGroupsChannel(lifecycleScope))
//        flutterEngine.plugins.add(StatsChannel(lifecycleScope))
    }

    private fun showAnnouncementNotification(rawId: Long, title: String, body: String, url: String) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }
        runCatching {
            val channelId = "kaser_announcements"
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                val mgr = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
                if (mgr.getNotificationChannel(channelId) == null) {
                    val channel = NotificationChannel(
                        channelId,
                        "Announcements",
                        NotificationManager.IMPORTANCE_HIGH,
                    )
                    mgr.createNotificationChannel(channel)
                }
            }
            val tapIntent = if (url.startsWith("https://")) {
                Intent(Intent.ACTION_VIEW, Uri.parse(url)).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            } else {
                (packageManager.getLaunchIntentForPackage(packageName) ?: Intent(this, MainActivity::class.java)).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                }
            }
            val notifId = 20400 + ((rawId and 0x7fffffffL) % 1000L).toInt()
            val pendingIntent = PendingIntent.getActivity(
                this,
                notifId,
                tapIntent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            val fallbackTitle = title.ifEmpty { applicationInfo.loadLabel(packageManager).toString() }
            val notification = NotificationCompat.Builder(this, channelId)
                .setSmallIcon(R.drawable.ic_stat_logo)
                .setContentTitle(fallbackTitle)
                .setContentText(body)
                .setStyle(NotificationCompat.BigTextStyle().bigText(body))
                .setPriority(NotificationCompat.PRIORITY_HIGH)
                .setAutoCancel(true)
                .setContentIntent(pendingIntent)
                .build()
            NotificationManagerCompat.from(this).notify(notifId, notification)
        }
    }

    fun reconnect() {
        connection.reconnect()
    }

    // Kaser VPN release-signing check: SHA-256 of the kaser release certificate
    @SuppressLint("NewApi", "PackageManagerGetSignatures")
    private fun isReleaseSignature(): Boolean {
        val bytes = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNING_CERTIFICATES)
                .signingInfo?.apkContentsSigners?.firstOrNull()?.toByteArray()
        } else {
            @Suppress("DEPRECATION")
            packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNATURES)
                .signatures?.firstOrNull()?.toByteArray()
        } ?: return false
        val digest = java.security.MessageDigest.getInstance("SHA-256").digest(bytes)
        return digest.joinToString("") { "%02X".format(it) } == EXPECTED_CERT_SHA256
    }

    // The start that is still waiting on a permission dialog. Every path that ends a start
    // completes it exactly once: true once the service is asked to start, false once it
    // cannot start (the reason goes out separately as a service alert). Main thread only.
    private var pendingStart: CompletableDeferred<Boolean>? = null

    /** Returns only after the permission dialogs are answered: true if the service was asked to start. */
    @SuppressLint("NewApi")
    suspend fun startService(): Boolean = withContext(Dispatchers.Main) {
        // A second start while the dialogs are open waits for them instead of opening more.
        pendingStart?.let { return@withContext it.await() }
        val start = CompletableDeferred<Boolean>().also { pendingStart = it }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && !ServiceNotification.checkPermission()) {
            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            startService0()
        }
        start.await()
    }

    private fun finishStart(started: Boolean) {
        pendingStart?.complete(started)
        pendingStart = null
    }

    private fun startService0() {
        lifecycleScope.launch(Dispatchers.IO) {
            if (Settings.rebuildServiceMode()) {
                connection.reconnect()
            }
            if (Settings.serviceMode == ServiceMode.VPN) {
                if (prepare()) {
                    return@launch
                }
            }
            // the app starts the core itself, over gRPC, once the service is up
            val intent = Intent(Application.application, Settings.serviceClass())
                .putExtra(BoxService.EXTRA_START_CORE, false)
            withContext(Dispatchers.Main) {
                val started = runCatching { ContextCompat.startForegroundService(this@MainActivity, intent) }
                    .onFailure { onServiceAlert(Alert.StartService, it.message) }
                    .isSuccess
                if (started) Settings.startedByUser = true
                finishStart(started)
            }
        }
    }

    /** True when the start cannot go on now: the VPN dialog is open, or preparing failed. */
    private suspend fun prepare() = withContext(Dispatchers.Main) {
        try {
            val intent = VpnService.prepare(this@MainActivity)
            if (intent != null) {
                prepareLauncher.launch(intent)
                true
            } else {
                false
            }
        } catch (e: Exception) {
            onServiceAlert(Alert.RequestVPNPermission, e.message)
            finishStart(false)
            true
        }
    }
    private val notificationPermissionLauncher =
        registerForActivityResult(
            ActivityResultContracts.RequestPermission(),
        ) { isGranted ->
            if (Settings.dynamicNotification && !isGranted) {
                onServiceAlert(Alert.RequestNotificationPermission, null)
                finishStart(false)
            } else {
                startService0()
            }
        }

    private val prepareLauncher =
        registerForActivityResult(
            ActivityResultContracts.StartActivityForResult(),
        ) { result ->
            if (result.resultCode == RESULT_OK) {
                startService0()
            } else {
                onServiceAlert(Alert.RequestVPNPermission, null)
                finishStart(false)
            }
        }

    override fun onServiceStatusChanged(status: Status) {
        serviceStatus.postValue(status)
    }

    override fun onServiceAlert(type: Alert, message: String?) {
        serviceAlerts.postValue(ServiceEvent(Status.Stopped, type, message))
    }




    private fun registerKaserNetworkCallback() {
        runCatching {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            unregisterKaserNetworkCallback()
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    runOnUiThread {
                        runCatching {
                            kaserSystemChannel?.invokeMethod("onNetworkAvailable", null)
                        }
                    }
                }
            }
            val request = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .build()
            cm.registerNetworkCallback(request, callback)
            kaserNetCallback = callback
        }
    }

    private fun unregisterKaserNetworkCallback() {
        val cb = kaserNetCallback ?: return
        kaserNetCallback = null
        runCatching {
            val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
            cm.unregisterNetworkCallback(cb)
        }
    }

    override fun onDestroy() {
        unregisterKaserNetworkCallback()
        kaserSystemChannel?.setMethodCallHandler(null)
        kaserSystemChannel = null
        connection.disconnect()
        super.onDestroy()
    }

    /**
     * The app picked in a share sheet opens in its own task. Without this the system starts it
     * in Kaser VPN's task, on top of this activity: after sharing a log to Telegram, the Kaser VPN
     * icon and its recents card brought back Telegram's share screen instead of Kaser VPN.
     * share_plus starts the sheet from here and has no option for it, so the flag is added to
     * the intent inside every chooser this activity starts (startActivity comes through here).
     */
    @Suppress("OVERRIDE_DEPRECATION", "DEPRECATION")
    override fun startActivityForResult(intent: Intent, requestCode: Int, options: Bundle?) {
        if (intent.action == Intent.ACTION_CHOOSER) {
            IntentCompat.getParcelableExtra(intent, Intent.EXTRA_INTENT, Intent::class.java)?.let { target ->
                target.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                intent.putExtra(Intent.EXTRA_INTENT, target)
            }
        }
        super.startActivityForResult(intent, requestCode, options)
    }

    @SuppressLint("NewApi")
    private fun grantNotificationPermission() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                NOTIFICATION_PERMISSION_REQUEST_CODE
            )
        }
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        if (requestCode == NOTIFICATION_PERMISSION_REQUEST_CODE) {
            if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                lifecycleScope.launch { startService() }
            } else onServiceAlert(Alert.RequestNotificationPermission, null)
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == VPN_PERMISSION_REQUEST_CODE) {
            if (resultCode == RESULT_OK) lifecycleScope.launch { startService() }
            else onServiceAlert(Alert.RequestVPNPermission, null)
        } else if (requestCode == NOTIFICATION_PERMISSION_REQUEST_CODE) {
            if (resultCode == RESULT_OK) lifecycleScope.launch { startService() }
            else onServiceAlert(Alert.RequestNotificationPermission, null)
        }
    }
}
