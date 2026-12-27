package io.github.garth.joseph

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.location.LocationRequest
import android.os.CancellationSignal

/**
 * Where the phone is now, for Joseph when it asks (`Joseph.Phone.Location`
 * on the server): one fix on request. Nothing is tracked, and no place
 * is kept on the phone, only the times of the last hour's reads. What
 * the server and Joseph keep of a fix is theirs to say (the app's
 * settings do).
 *
 * It is off until the user turns it on in a question the app puts
 * itself, and the switch is kept here, on the phone. A request that
 * comes while it is off is answered "off", whatever the server believes.
 * Each fix that is given shows the user a notification ([Notices.read]),
 * and while Android does not let the app show one, none is given. The
 * rules are [Locator]'s, and this is the phone it asks.
 *
 * The fix comes from Android's own fused provider, which on a phone with
 * Google's services is Google's and needs no library of theirs in the
 * app. The connection runs while the app is closed, so Android has to
 * allow the location "all the time", which the user sets on the app's
 * page in the phone's settings.
 *
 * It is also the phone [Nearby] asks for the weather, which has other
 * rules: the app is on the screen then, so the location "while using the
 * app" is enough, and no notification is shown.
 */
class Where(private val context: Context, private val notices: Notices) : Locator.Phone, Locator.Store, Nearby.Phone {
    private val preferences = context.applicationContext.getSharedPreferences(STORE, Context.MODE_PRIVATE)
    private val manager = context.getSystemService(LocationManager::class.java)

    /** Why there is no fix, in the server's words for it. */
    enum class Problem(val word: String) {
        OFF(Locator.OFF),

        /** Android's location permission is missing. */
        PERMISSION("permission"),

        /** Android allows it only while the app is open. */
        BACKGROUND("background"),

        /** The app may not show the notification that says it was read. */
        NOTIFICATIONS(Locator.NOTIFICATIONS),

        /** Location is switched off on the phone. */
        DISABLED("disabled"),
    }

    /** Whether the user has let Joseph ask. */
    var allowed: Boolean
        get() = preferences.getBoolean(ALLOWED, false)
        set(value) = preferences.edit().putBoolean(ALLOWED, value).apply()

    override var reads: String?
        get() = preferences.getString(READS, null)
        set(value) = preferences.edit().putString(READS, value).apply()

    /** What stands in the way of a fix now, or null when nothing does. */
    fun standing(): Problem? = when {
        !allowed -> Problem.OFF
        !granted(Manifest.permission.ACCESS_COARSE_LOCATION) -> Problem.PERMISSION
        !granted(Manifest.permission.ACCESS_BACKGROUND_LOCATION) -> Problem.BACKGROUND
        !notices.canSayRead() -> Problem.NOTIFICATIONS
        !manager.isLocationEnabled -> Problem.DISABLED
        else -> null
    }

    override fun problem(): String? = standing()?.word

    override fun barred(): String? = when {
        !allowed -> Problem.OFF.word
        !granted(Manifest.permission.ACCESS_COARSE_LOCATION) -> Problem.PERMISSION.word
        !manager.isLocationEnabled -> Problem.DISABLED.word
        else -> null
    }

    override fun last(): Nearby.Place? = try {
        manager.getLastKnownLocation(LocationManager.FUSED_PROVIDER)?.let(::place)
    } catch (_: SecurityException) {
        null
    } catch (_: IllegalArgumentException) {
        null
    }

    private fun place(fix: Location) = Nearby.Place(fix.latitude, fix.longitude, fix.elapsedRealtimeAgeMillis)

    /** How the page is told it stands: "off", "on", or what is in the way. */
    fun state(): String = when (val problem = standing()) {
        null -> "on"
        Problem.DISABLED -> "on"
        else -> problem.word
    }

    private fun granted(permission: String): Boolean =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    /**
     * Asks Android for a fix and hands it to [then] on the main thread,
     * or null when none came within [SECONDS]. The caller has seen that
     * [problem] is null. What it answers stops Android looking.
     */
    override fun find(then: (Locator.Fix?) -> Unit): () -> Unit =
        current(LocationRequest.QUALITY_HIGH_ACCURACY, SECONDS * 1000) { fix ->
            then(
                fix?.let {
                    Locator.Fix(it.latitude, it.longitude, if (it.hasAccuracy()) it.accuracy else null, it.time, it.provider)
                }
            )
        }

    /** As [find], for the weather: roughly is enough, and the user is waiting. */
    override fun look(then: (Nearby.Place?) -> Unit): () -> Unit =
        current(LocationRequest.QUALITY_BALANCED_POWER_ACCURACY, Nearby.WAIT_MS) { fix -> then(fix?.let(::place)) }

    private fun current(quality: Int, wait: Long, then: (Location?) -> Unit): () -> Unit {
        val executor = context.mainExecutor
        val signal = CancellationSignal()
        val request = LocationRequest.Builder(0).setQuality(quality).setDurationMillis(wait).build()
        try {
            manager.getCurrentLocation(LocationManager.FUSED_PROVIDER, request, signal, executor) { fix -> then(fix) }
        } catch (_: SecurityException) {
            executor.execute { then(null) }
        } catch (_: IllegalArgumentException) {
            // A phone with no fused provider.
            executor.execute { then(null) }
        }
        return { signal.cancel() }
    }

    override fun say(count: Int): Boolean = notices.read(count)

    companion object {
        /** How long Android is given to find where the phone is. */
        const val SECONDS = 25L

        private const val STORE = "where"
        private const val ALLOWED = "allowed"
        private const val READS = "reads"
    }
}
