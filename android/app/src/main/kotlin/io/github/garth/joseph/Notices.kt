package io.github.garth.joseph

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent

/**
 * The notifications the server sends over the app's own connection
 * (`Joseph.Phone.Outbox` on the server): what Joseph said, and a task
 * that waits for a decision. The server decides when, with the same rule
 * as for a browser, and masks secrets before it sends. The app shows
 * what it is given, and clears it when the server says it no longer
 * matters.
 *
 * Each kind has a category in Android's settings, so that one can be
 * silenced without the other. On a locked screen Android shows the words
 * or hides them as the phone is set to for private notifications.
 */
class Notices(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)

    /** Makes the categories. Safe to call again: Android keeps what the user has changed. */
    fun prepare() {
        manager.createNotificationChannel(
            NotificationChannel(MESSAGES, context.getString(R.string.notices_messages), NotificationManager.IMPORTANCE_HIGH)
                .apply { description = context.getString(R.string.notices_messages_about) }
        )
        manager.createNotificationChannel(
            NotificationChannel(DECISIONS, context.getString(R.string.notices_decisions), NotificationManager.IMPORTANCE_HIGH)
                .apply { description = context.getString(R.string.notices_decisions_about) }
        )
    }

    /** Whether Android lets the app show notifications at all. */
    fun allowed(): Boolean = manager.areNotificationsEnabled()

    fun show(notice: Protocol.Message.Notify) {
        val open = PendingIntent.getActivity(
            context,
            notice.tag.hashCode(),
            Intent(context, MainActivity::class.java)
                .setAction(ACTION_OPEN)
                .putExtra(EXTRA_PAGE, notice.url)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val channel = if (notice.category == CATEGORY_PERMISSION) DECISIONS else MESSAGES
        val notification = Notification.Builder(context, channel)
            .setSmallIcon(R.drawable.ic_stat_joseph)
            .setContentTitle(notice.title)
            .setContentText(notice.body)
            .setStyle(Notification.BigTextStyle().bigText(notice.body))
            .setContentIntent(open)
            .setAutoCancel(true)
            .setShowWhen(true)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .apply { extras.putString(EXTRA_CATEGORY, notice.category) }
            .build()
        // The tag names it, so a later one with the same tag takes its place.
        manager.notify(notice.tag, ID, notification)
    }

    /** Clears the notification with the tag, or every one of the category. */
    fun dismiss(dismissal: Protocol.Message.Dismiss) {
        dismissal.tag?.let { manager.cancel(it, ID) }
        dismissal.category?.let { category ->
            manager.activeNotifications
                .filter { it.id == ID && it.notification.extras.getString(EXTRA_CATEGORY) == category }
                .forEach { manager.cancel(it.tag, ID) }
        }
    }

    /** Clears every notification the server sent, as when the app is disconnected. */
    fun clear() {
        manager.activeNotifications.filter { it.id == ID }.forEach { manager.cancel(it.tag, ID) }
    }

    companion object {
        /** A press on a notification starts the activity with this and the page to open. */
        const val ACTION_OPEN = "io.github.garth.joseph.OPEN"
        const val EXTRA_PAGE = "page"

        private const val MESSAGES = "messages"
        private const val DECISIONS = "decisions"
        private const val CATEGORY_PERMISSION = "permission"
        private const val EXTRA_CATEGORY = "joseph.category"

        /** Every notification from the server has this number and a tag of its own. The connection's own is 1. */
        private const val ID = 2
    }
}
