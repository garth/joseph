package io.github.garth.joseph

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.widget.Toast

/**
 * Hands a link the page followed to another app, as [Server.destination]
 * decides: a web page to the phone's browser, `mailto:` and the like to
 * the app that takes them, and an `intent:` link to the app it names.
 */
object Links {
    fun open(activity: Activity, link: Uri, destination: Destination) {
        when (destination) {
            Destination.OUTSIDE -> view(activity, Intent(Intent.ACTION_VIEW, link))
            Destination.INTENT -> intent(activity, link.toString())
            Destination.APP, Destination.NOWHERE -> Unit
        }
    }

    /**
     * An `intent:` link is read as Chrome reads one: it may only open an
     * activity that takes links from a browser, never a component or
     * selector the page names, and it can grant nothing (the flags are
     * dropped, so no `FLAG_GRANT_*` reaches the app's own files). When no
     * app takes it, its `browser_fallback_url` opens, if that is a web
     * page.
     */
    private fun intent(activity: Activity, link: String) {
        val intent = parse(link) ?: return
        val fallback = intent.getStringExtra(FALLBACK)
        intent.apply {
            component = null
            selector = null
            flags = 0
            addCategory(Intent.CATEGORY_BROWSABLE)
        }
        try {
            activity.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            val web = fallback?.let(Uri::parse)
            if (web != null && web.scheme in setOf("http", "https")) {
                view(activity, Intent(Intent.ACTION_VIEW, web))
            } else {
                none(activity)
            }
        } catch (_: RuntimeException) {
            // A SecurityException, or a FileUriExposedException for a
            // `file:` address in the link.
            none(activity)
        }
    }

    /**
     * The intent an `intent:` link names, or null when Android cannot read
     * it. `Intent.parseUri` throws more than `URISyntaxException`: a typed
     * extra that is not a number (`i.n=abc`) or a bad `flags=` throws
     * `NumberFormatException`, and an uncaught one would end the app.
     */
    internal fun parse(
        link: String,
        parser: (String) -> Intent = { Intent.parseUri(it, Intent.URI_INTENT_SCHEME) },
    ): Intent? =
        try {
            parser(link)
        } catch (_: Exception) {
            null
        }

    private fun view(activity: Activity, intent: Intent) {
        try {
            activity.startActivity(intent.addCategory(Intent.CATEGORY_BROWSABLE))
        } catch (_: ActivityNotFoundException) {
            none(activity)
        } catch (_: RuntimeException) {
            none(activity)
        }
    }

    private fun none(activity: Activity) {
        Toast.makeText(activity, activity.getString(R.string.link_no_app), Toast.LENGTH_SHORT).show()
    }

    private const val FALLBACK = "browser_fallback_url"
}
