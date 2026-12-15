package com.hiddify.hiddify.bg

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import com.hiddify.hiddify.Application
import com.hiddify.hiddify.Settings
import kotlinx.coroutines.DelicateCoroutinesApi
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.GlobalScope
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

/**
 * Kaser: connects by itself when the phone starts.
 *
 * Only when the user turned that on in settings (the app writes the same preference this reads),
 * and only when there is a config to connect with, so a device with nothing selected is left alone.
 * With the switch off this receiver does nothing at all: the app keeps the behaviour it had before,
 * where a reboot never started the tunnel by itself.
 *
 * The start is the same one the quick-settings tile and the shortcut use, so the core comes up with
 * no app UI in front of it. Android 12+ may refuse a foreground start from the background; that is
 * logged and swallowed, because a boot receiver has nobody to report it to.
 */
class BootReceiver : BroadcastReceiver() {
    @OptIn(DelicateCoroutinesApi::class)
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Intent.ACTION_BOOT_COMPLETED) return
        // A receiver's process is not set up by Application.onCreate alone: it says so itself.
        Application.initialize(context)
        GlobalScope.launch(Dispatchers.IO) {
            if (!Settings.connectOnBoot) return@launch
            val config = Settings.activeConfigPath
            if (config.isBlank() || !File(config).exists()) {
                Log.i(TAG, "no config to connect with, leaving the tunnel off")
                return@launch
            }
            Log.i(TAG, "connecting on boot, as the user asked")
            Settings.startedByUser = true
            withContext(Dispatchers.Main) {
                BoxService.start(startCore = true)
            }
        }
    }

    companion object {
        private const val TAG = "A/BootReceiver"
    }
}
