package com.hiddify.hiddify.bg

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.VpnService
import android.os.Build
import android.os.UserManager
import android.util.Log
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.Settings
import com.hiddify.hiddify.constant.ServiceMode
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.io.File

/**
 * Kaser: connects by itself when the phone starts.
 *
 * Only when the user turned that on in settings (the app writes the same preference this reads),
 * and only when there is a config to connect with, so a device with nothing selected is left alone.
 * With the switch off this receiver does nothing at all: the app keeps the behaviour it had before,
 * where a reboot never started the tunnel by itself.
 *
 * Starts the foreground service immediately during BOOT_COMPLETED (inside Android 12–16's boot
 * exemption window) with EXTRA_WAIT_FOR_NETWORK so the service waits for internet if Wi-Fi or
 * Ethernet is still coming up at boot instead of failing or entering long watchdog backoff.
 */
class BootReceiver : BroadcastReceiver() {
    @OptIn(DelicateCoroutinesApi::class)
    override fun onReceive(context: Context, intent: Intent) {
        val action = intent.action
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_LOCKED_BOOT_COMPLETED &&
            action != ACTION_QUICKBOOT_POWERON &&
            action != ACTION_HTC_QUICKBOOT_POWERON
        ) return
        // Credential-encrypted SharedPreferences cannot be read before the user unlocks on Android N+.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            val um = context.getSystemService(Context.USER_SERVICE) as? UserManager
            if (um != null && !um.isUserUnlocked) {
                Log.i(TAG, "user storage still locked on $action, waiting for BOOT_COMPLETED")
                return
            }
        }
        // A receiver's process is not set up by Application.onCreate alone: it says so itself.
        Application.initialize(context)
        val appContext = context.applicationContext
        val pending = goAsync()
        GlobalScope.launch(Dispatchers.IO) {
            try {
                withTimeoutOrNull(RECEIVER_TIMEOUT_MS) {
                    if (!Settings.connectOnBoot) return@withTimeoutOrNull
                    if (Settings.serviceMode == ServiceMode.VPN && VpnService.prepare(appContext) != null) {
                        Log.i(TAG, "VPN permission not granted yet, leaving the tunnel off at boot")
                        return@withTimeoutOrNull
                    }
                    val config = Settings.activeConfigPath
                    if (config.isBlank()) {
                        Log.i(TAG, "no config to connect with, leaving the tunnel off")
                        return@withTimeoutOrNull
                    }
                    // External storage may not be mounted immediately at BOOT_COMPLETED.
                    var exists = File(config).exists()
                    var waitedMs = 0L
                    while (!exists && waitedMs < STORAGE_WAIT_MS) {
                        delay(STORAGE_POLL_MS)
                        waitedMs += STORAGE_POLL_MS
                        exists = File(config).exists()
                    }
                    if (!exists) {
                        Log.i(TAG, "config file not available after ${waitedMs}ms, leaving the tunnel off")
                        return@withTimeoutOrNull
                    }
                    Log.i(TAG, "connecting on boot ($action), as the user asked")
                    Settings.startedByUser = true
                    BoxService.startNow(
                        startCore = true,
                        waitForNetwork = true,
                        context = appContext,
                    )
                } ?: Log.w(TAG, "boot receiver timed out before finishing")
            } catch (e: Exception) {
                Log.e(TAG, "boot receiver failed", e)
            } finally {
                pending.finish()
            }
        }
    }

    companion object {
        private const val TAG = "A/BootReceiver"
        private const val ACTION_QUICKBOOT_POWERON = "android.intent.action.QUICKBOOT_POWERON"
        private const val ACTION_HTC_QUICKBOOT_POWERON = "com.htc.intent.action.QUICKBOOT_POWERON"
        private const val STORAGE_WAIT_MS = 8_000L
        private const val STORAGE_POLL_MS = 1_000L
        private const val RECEIVER_TIMEOUT_MS = 9_500L
    }
}
