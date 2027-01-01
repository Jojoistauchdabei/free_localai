package com.orailnoor.privatelm

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build

class BootReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED ||
            intent.action == "android.intent.action.QUICKBOOT_POWERON") {
            // Starting the activity lets Dart restore persisted background
            // state on startup (NodeBackgroundService and the Shizuku
            // watchdog re-arm themselves in ShizukuService.init when their
            // flags are set - the watchdog shell loop does not survive a
            // reboot).
            val launchIntent = context.packageManager
                .getLaunchIntentForPackage(context.packageName) ?: return
            launchIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
                context.startActivity(launchIntent)
            } else if (wasRunningInBackground(context)) {
                askToResume(context, launchIntent)
            }
        }
    }

    /** True when the restart ended flutter_background_service. The plugin
     *  clears this flag on every start and sets it when the app stops it. */
    private fun wasRunningInBackground(context: Context): Boolean {
        val service = context.getSharedPreferences(
            "id.flutter.background_service", Context.MODE_PRIVATE)
        return service.contains("is_manually_stopped") &&
            !service.getBoolean("is_manually_stopped", true)
    }

    /** Android 10+ ignores activities started from here, so the user has to
     *  open the app. */
    private fun askToResume(context: Context, launchIntent: Intent) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        manager.createNotificationChannel(NotificationChannel(
            CHANNEL_ID, "After a restart", NotificationManager.IMPORTANCE_DEFAULT))
        val open = PendingIntent.getActivity(
            context, 0, launchIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        manager.notify(NOTIFICATION_ID, Notification.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle("PrivateLM is not running")
            .setContentText("The phone was restarted. Tap to continue in the background.")
            .setContentIntent(open)
            .setAutoCancel(true)
            .build())
    }

    private companion object {
        const val CHANNEL_ID = "boot_resume"
        const val NOTIFICATION_ID = 4111
    }
}
