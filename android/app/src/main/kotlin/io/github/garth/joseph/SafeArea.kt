package io.github.garth.joseph

/**
 * Whether the page can be drawn under the system's bars. That needs a
 * WebView that tells the page where the bars are, as
 * env(safe-area-inset-*), so that the page keeps its header and message
 * box clear of them. Android System WebView does so from version 136 for a
 * WebView that fills the screen (see the "Insets" notes in
 * Chromium's android_webview/docs). With an older one, or one whose version cannot be read, the
 * app keeps the page clear of the bars itself.
 *
 * Nothing here needs Android, so it is tested on its own.
 */
object SafeArea {
    /** The first version of Android System WebView that passes the insets on. */
    const val FIRST_WEBVIEW = 136

    /** [version] is the WebView package's version name, such as "157.0.8103.78". */
    fun reported(version: String?): Boolean {
        val major = version?.substringBefore('.')?.trim()?.toIntOrNull() ?: return false
        return major >= FIRST_WEBVIEW
    }
}
