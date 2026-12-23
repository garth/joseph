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
    private val preferences = context.applicationContext.getSharedPreferences(STORE, Context.MODE_PRIVATE)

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
        manager.createNotificationChannel(
            // Apart from the messages, so that silencing those does not
            // silence a warning.
            NotificationChannel(LOGINS, context.getString(R.string.notices_logins), NotificationManager.IMPORTANCE_HIGH)
                .apply { description = context.getString(R.string.notices_logins_about) }
        )
        manager.createNotificationChannel(
            // It sounds like any other notification, since it says that
            // something was read from the phone.
            NotificationChannel(ACCESS, context.getString(R.string.notices_access), NotificationManager.IMPORTANCE_DEFAULT)
                .apply { description = context.getString(R.string.notices_access_about) }
        )
    }

    /** Whether Android lets the app show notifications at all. */
    fun allowed(): Boolean = manager.areNotificationsEnabled()

    /**
     * Shows [notice], and answers whether it did. It does not when
     * Android does not let the app show notifications, or when the app
     * has shown this number before: the server sends one again when it
     * missed the acknowledgement, and the user may have swiped the first
     * away since.
     */
    fun show(notice: Protocol.Message.Notify): Shown {
        if (!allowed()) return Shown.NOT_ALLOWED
        val recent = Recent(preferences.getString(RECENT, null))
        if (notice.id in recent) return Shown.BEFORE
        post(notice)
        recent.add(notice.id)
        preferences.edit().putString(RECENT, recent.toString()).apply()
        return Shown.NOW
    }

    /** What became of a notification the server sent. */
    enum class Shown {
        NOW,

        /** It was shown when the server sent it the first time. */
        BEFORE,

        /** Android does not let the app show notifications. */
        NOT_ALLOWED,
    }

    private fun post(notice: Protocol.Message.Notify) {
        // Android takes two of these for the same when only their extras
        // differ, and would then open one notification's page for
        // another. The identifier tells them apart.
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .setAction(ACTION_OPEN)
                .setIdentifier(notice.tag)
                .putExtra(EXTRA_PAGE, notice.url)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val channel = when (notice.category) {
            CATEGORY_PERMISSION -> DECISIONS
            CATEGORY_LOGIN -> LOGINS
            else -> MESSAGES
        }
        val notification = Notification.Builder(context, channel)
            .setSmallIcon(R.drawable.ic_stat_joseph)
            .setContentTitle(notice.title)
            .setContentText(notice.body)
            .setStyle(Notification.BigTextStyle().bigText(notice.body))
            .setContentIntent(open)
            .setAutoCancel(true)
            // One that takes the place of another with its tag, the
            // catch-up for one, does not sound again.
            .setOnlyAlertOnce(true)
            .setShowWhen(true)
            .setCategory(Notification.CATEGORY_MESSAGE)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .apply { extras.putString(EXTRA_CATEGORY, notice.category) }
            .build()
        // The tag names it, so a later one with the same tag takes its place.
        manager.notify(notice.tag, ID, notification)
    }

    /**
     * Whether the app can show the user that Joseph read where the phone
     * is: Android lets it show notifications, and the user has not
     * blocked the kind that says so. While it cannot, the phone gives no
     * location ([Locator]).
     */
    fun canSayRead(): Boolean {
        if (!allowed()) return false
        val channel = manager.getNotificationChannel(ACCESS) ?: return false
        return channel.importance != NotificationManager.IMPORTANCE_NONE
    }

    /**
     * Tells the user that Joseph has just read where the phone is, for
     * the [count]th time in an hour, and answers whether it could. It is
     * the app's own word and not the server's, so nothing the server
     * sends clears it or keeps it from showing. Each read has a
     * notification of its own, with its time, so that several are seen
     * as several, and from the second on it says how many there were.
     */
    fun read(count: Int): Boolean {
        if (!canSayRead()) return false
        val time = System.currentTimeMillis()
        val notification = Notification.Builder(context, ACCESS)
            .setSmallIcon(R.drawable.ic_stat_joseph)
            .setContentTitle(context.getString(R.string.notices_location_read))
            .apply {
                if (count > 1) setContentText(context.getString(R.string.notices_location_read_count, count))
            }
            .setWhen(time)
            .setShowWhen(true)
            .setAutoCancel(true)
            .setCategory(Notification.CATEGORY_STATUS)
            .build()
        // The tag keeps one from taking another's place.
        manager.notify("read-$time", READ, notification)
        return true
    }

    /**
     * Tells the user that the server no longer takes this phone's key, so
     * nothing arrives here any more. [elsewhere] is whether the server
     * said that another device logged this one out in Settings, which is
     * then the warning: only that is said to be someone's doing. It is
     * the app's own word, shown after [clear], since a login warning the
     * server had queued for this phone is deleted with the phone's
     * device, and someone who logged in elsewhere may have logged the
     * phone out before the warning reached it. Its press opens the app.
     */
    fun ended(elsewhere: Boolean) {
        if (!allowed()) return
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        val title = if (elsewhere) R.string.notices_logged_out else R.string.notices_ended
        val text = context.getString(if (elsewhere) R.string.notices_logged_out_body else R.string.notices_ended_body)
        val notification = Notification.Builder(context, LOGINS)
            .setSmallIcon(R.drawable.ic_stat_joseph)
            .setContentTitle(context.getString(title))
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setContentIntent(open)
            .setAutoCancel(true)
            .setShowWhen(true)
            .setCategory(Notification.CATEGORY_STATUS)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .build()
        manager.notify(ENDED, notification)
    }

    /** Clears the notification with the tag, every one of the category, or all of them. */
    fun dismiss(dismissal: Protocol.Message.Dismiss) {
        if (dismissal.all) clear()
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

        private const val STORE = "notices"
        private const val RECENT = "recent"
        private const val MESSAGES = "messages"
        private const val DECISIONS = "decisions"
        private const val LOGINS = "logins"
        private const val ACCESS = "access"
        private const val CATEGORY_PERMISSION = "permission"
        private const val CATEGORY_LOGIN = "login"
        private const val EXTRA_CATEGORY = "joseph.category"

        /** Every notification from the server has this number and a tag of its own. The connection's own is 1. */
        private const val ID = 2

        /** The app's own word that the phone's location was read, each with a tag of its own. */
        private const val READ = 3

        /** The app's own word that the server no longer takes the phone's key. */
        private const val ENDED = 4
    }
}
