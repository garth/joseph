package io.github.garth.joseph

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import android.util.Log

/**
 * Keeps a reply that is being read aloud audible with the screen off or
 * another app in front. It plays nothing itself: Player and Speech do, and
 * Android 17 mutes them there unless the app has a foreground service. The
 * connection's own (ConnectionService) would do, but it runs only while the
 * phone is connected. [ReadingHold] says when this one runs.
 *
 * Its notification says that a reply is read, never what the reply says,
 * so it may show on the lock screen. Its Stop button ends the reading. If
 * the user has blocked the app's notifications the service runs all the
 * same, so nothing is asked for here.
 *
 * Everything here runs on the main thread, as MainActivity does.
 */
class ReadingService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            hold.stopReading()
            // The button of a notification that had just gone. The start of
            // the next reading may be waiting behind it, and Android ends
            // the app if the service stops before that one is dealt with.
            if (running !== this) stopSelf(startId)
            return START_NOT_STICKY
        }
        running = this
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, getString(R.string.reading_channel), NotificationManager.IMPORTANCE_LOW).apply {
                description = getString(R.string.reading_channel_about)
                setShowBadge(false)
            }
        )
        try {
            startForeground(
                NOTIFICATION,
                notification(hold.wanted ?: ReadingHold.For.READING),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
            )
            hold.began()
        } catch (_: ForegroundServiceStartNotAllowedException) {
            refused()
            stopSelf(startId)
        }
        // The reading is over if Android has to stop the app.
        return START_NOT_STICKY
    }

    // The app was swiped away. Android may take a while to destroy the
    // activity, which would read on until then.
    override fun onTaskRemoved(rootIntent: Intent?) {
        hold.stopReading()
    }

    override fun onDestroy() {
        if (running === this) {
            running = null
            hold.ended()
        }
        super.onDestroy()
    }

    private fun show(what: ReadingHold.For) =
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION, notification(what))

    private fun notification(what: ReadingHold.For): Notification {
        val text = when (what) {
            ReadingHold.For.READING -> R.string.reading_now
            ReadingHold.For.REPLY -> R.string.reading_due
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val stop = PendingIntent.getService(
            this,
            0,
            Intent(this, ReadingService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_joseph)
            .setContentTitle(getString(text))
            .setContentIntent(open)
            .addAction(Notification.Action.Builder(null, getString(R.string.reading_stop), stop).build())
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            // It holds nothing of the conversation.
            .setVisibility(Notification.VISIBILITY_PUBLIC)
            .build()
    }

    companion object {
        private const val TAG = "JosephReading"
        private const val CHANNEL = "reading"
        private const val ACTION_STOP = "io.github.garth.joseph.STOP_READING"

        /** ConnectionService has 1, and Notices 2 to 4. */
        private const val NOTIFICATION = 5

        private var running: ReadingService? = null
        private var app: Context? = null

        private val hold = ReadingHold(object : ReadingHold.Service {
            override fun start(): Boolean {
                val context = app ?: return false
                return try {
                    context.startForegroundService(Intent(context, ReadingService::class.java))
                    true
                } catch (_: ForegroundServiceStartNotAllowedException) {
                    refused()
                    false
                }
            }

            override fun show(what: ReadingHold.For) {
                running?.show(what)
            }

            override fun stop() {
                val service = running
                running = null
                service?.stopSelf()
            }
        })

        /** A MainActivity was created. `stopReading` is what the notification's Stop does. */
        fun open(context: Context, stopReading: () -> Unit) {
            app = context.applicationContext
            hold.open(stopReading)
        }

        /** The MainActivity with that `stopReading` is gone. */
        fun close(stopReading: () -> Unit) = hold.close(stopReading)

        /** Runs the service for `what`, or stops it when that is null, unless another MainActivity has taken over. */
        fun want(stopReading: () -> Unit, what: ReadingHold.For?) = hold.want(stopReading, what)

        // The reading goes on: it can be heard once the app is back in sight.
        private fun refused() = Log.i(TAG, "Android did not let the reading go on out of sight")
    }
}
