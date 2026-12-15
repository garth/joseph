package io.github.garth.joseph

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Starts the app's connection again after the phone has started and
 * after the app has been updated, both of which stop it. Android only
 * tells an app that the phone has started once it has been unlocked for
 * the first time, and only then can the app's key be used.
 */
class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED -> ConnectionService.start(context)
        }
    }
}
