package com.example.nw_man

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.core.content.ContextCompat

/**
 * Handles the "Delete old session & retry" notification action.
 *
 * This receiver deliberately does not reference MainActivity. It forwards the
 * action directly to WifiMonitorService, which owns the portal session and
 * the in-memory credentials while the service process is alive.
 */
class NotificationActionReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != WifiMonitorService.ACTION_DELETE_OLD_SESSION) {
            return
        }

        val serviceIntent = Intent(
            context,
            WifiMonitorService::class.java
        ).apply {
            action = WifiMonitorService.ACTION_DELETE_OLD_SESSION
        }

        try {
            ContextCompat.startForegroundService(context, serviceIntent)
        } catch (e: Exception) {
            Log.e(
                "CollegeLogin",
                "Could not start Wi-Fi service from notification action.",
                e
            )
        }
    }
}
