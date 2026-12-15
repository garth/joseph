package io.github.garth.joseph

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationManager
import android.location.LocationRequest
import android.os.CancellationSignal
import java.util.concurrent.Executor

/**
 * Where the phone is now, for Joseph when it asks (`Joseph.Phone.Location`
 * on the server): one fix on request. Nothing is tracked and nothing is
 * kept, here or there.
 *
 * It is off until the user turns it on in a question the app puts
 * itself, and the switch is kept here, on the phone. A request that
 * comes while it is off is answered "off", whatever the server believes.
 * Each fix that is given shows the user a notification ([Notices.read]).
 *
 * The fix comes from Android's own fused provider, which on a phone with
 * Google's services is Google's and needs no library of theirs in the
 * app. The connection runs while the app is closed, so Android has to
 * allow the location "all the time", which the user sets on the app's
 * page in the phone's settings.
 */
class Where(private val context: Context) {
    private val preferences = context.applicationContext.getSharedPreferences(STORE, Context.MODE_PRIVATE)
    private val manager = context.getSystemService(LocationManager::class.java)

    /** Why there is no fix, in the server's words for it. */
    enum class Problem(val word: String) {
        OFF("off"),

        /** Android's location permission is missing. */
        PERMISSION("permission"),

        /** Android allows it only while the app is open. */
        BACKGROUND("background"),

        /** Location is switched off on the phone. */
        DISABLED("disabled"),

        /** No fix came in time. */
        TIMEOUT("timeout"),
    }

    /** Whether the user has let Joseph ask. */
    var allowed: Boolean
        get() = preferences.getBoolean(ALLOWED, false)
        set(value) = preferences.edit().putBoolean(ALLOWED, value).apply()

    /** What stands in the way of a fix now, or null when nothing does. */
    fun problem(): Problem? = when {
        !allowed -> Problem.OFF
        !granted(Manifest.permission.ACCESS_COARSE_LOCATION) -> Problem.PERMISSION
        !granted(Manifest.permission.ACCESS_BACKGROUND_LOCATION) -> Problem.BACKGROUND
        !manager.isLocationEnabled -> Problem.DISABLED
        else -> null
    }

    /** How the page is told it stands: "off", "on", or what is in the way. */
    fun state(): String = when (val problem = problem()) {
        null -> "on"
        Problem.DISABLED -> "on"
        else -> problem.word
    }

    private fun granted(permission: String): Boolean =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    /**
     * Asks Android for a fix and hands it to [then] on [executor], or null
     * when none came within [SECONDS]. The caller has seen that [problem]
     * is null.
     */
    fun fix(executor: Executor, then: (Location?) -> Unit) {
        val request = LocationRequest.Builder(0)
            .setQuality(LocationRequest.QUALITY_HIGH_ACCURACY)
            .setDurationMillis(SECONDS * 1000)
            .build()
        try {
            manager.getCurrentLocation(LocationManager.FUSED_PROVIDER, request, CancellationSignal(), executor) { then(it) }
        } catch (_: SecurityException) {
            executor.execute { then(null) }
        } catch (_: IllegalArgumentException) {
            // A phone with no fused provider.
            executor.execute { then(null) }
        }
    }

    companion object {
        /** How long Android is given to find where the phone is. */
        const val SECONDS = 25L

        private const val STORE = "where"
        private const val ALLOWED = "allowed"
    }
}
