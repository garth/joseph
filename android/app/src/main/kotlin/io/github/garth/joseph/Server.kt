package io.github.garth.joseph

import java.net.URI
import java.net.URISyntaxException

/** Where a link the page asks for is opened. */
enum class Destination {
    /** In the app: it is the server's own. */
    APP,

    /** In whichever other app takes it: the browser, the mail app, the dialler. */
    OUTSIDE,

    /**
     * An `intent:` link, which names the app that is to take it. It is
     * handed to the system as a link a browser would hand over, never
     * loaded in the app.
     */
    INTENT,

    /** Nowhere. */
    NOWHERE,
}

/**
 * The Joseph server this build of the app belongs to, from the address it
 * was built with. Nothing here needs Android, so it is tested on its own.
 */
class Server(address: String) {
    private val uri = URI(address)

    /** The page the app opens on. */
    val start: String = address.trimEnd('/') + "/"

    /** Scheme, host and port, as a browser writes an origin. */
    val origin: String = originOf(uri) ?: throw IllegalArgumentException("not a web address: $address")

    val host: String = uri.host

    /**
     * Only the server's own pages are shown in the app. Any other web
     * page, and links that belong to another app, are handed over, and
     * what is left (`javascript:`, `file:`, `content:` and so on) is
     * dropped.
     *
     * A task's files ([FILES_PATH]) are the server's but not the app's
     * pages: a page, a PDF or a video an agent made opens in the phone's
     * browser, which shows it with its own controls and needs its own
     * login to Joseph. A file asked for as a download
     * (`?download=1`) stays, and [Downloads] saves it with the app's
     * login.
     */
    fun destination(link: String): Destination {
        val target = try {
            URI(link)
        } catch (_: URISyntaxException) {
            return Destination.NOWHERE
        }
        return when (target.scheme?.lowercase()) {
            "http", "https" -> when {
                originOf(target) != origin -> Destination.OUTSIDE
                taskFile(target) && !download(target) -> Destination.OUTSIDE
                else -> Destination.APP
            }
            "mailto", "tel", "sms", "geo" -> Destination.OUTSIDE
            "intent" -> Destination.INTENT
            else -> Destination.NOWHERE
        }
    }

    /** Whether [link] is on the server, whether or not the app shows it. */
    fun own(link: String): Boolean =
        try {
            originOf(URI(link)) == origin
        } catch (_: URISyntaxException) {
            false
        }

    private fun taskFile(target: URI): Boolean =
        target.normalize().rawPath?.startsWith(FILES_PATH) == true

    private fun download(target: URI): Boolean =
        target.rawQuery?.split('&')?.contains("download=1") == true

    /**
     * Whether an answer that says something is down (502 to 504) is the
     * server's own word about the editor, which it marks with
     * [EDITOR_HEADER]: the editor is restarting or not answering, and the
     * answer is a page that says so. The server itself was reached, so
     * that page is shown. Without the mark, the answer is from a proxy in
     * front of a server that is down.
     */
    fun editorAnswer(headers: Map<String, String>?): Boolean =
        headers != null && headers.keys.any { it.equals(EDITOR_HEADER, ignoreCase = true) }

    /**
     * The address a press on a notification opens, for the path the
     * server sent with it, or null when the path is none of the pages a
     * notification is about: the conversation, a session and the
     * settings, at either of their addresses. Anything else, an address on another host included, opens
     * the conversation instead. The activity that takes the press can be
     * started by any app, so this is all such an app can make it show.
     */
    fun notificationPage(path: String?): String? {
        if (path == null) return null
        val known = path == "/" || path in SETTINGS || SESSION_PAGE.matches(path)
        return if (known) origin + path else null
    }

    /** The address the page fetches a shared file from. The app answers it itself. */
    fun shareUrl(share: String, index: Int): String = "$origin$SHARE_PATH$share/$index"

    /**
     * The share and the file a path names, when it is one of [shareUrl]'s.
     * The path is all that is looked at: the caller has checked the host.
     */
    fun shareRequest(path: String?): Pair<String, Int>? {
        if (path == null || !path.startsWith(SHARE_PATH)) return null
        val parts = path.removePrefix(SHARE_PATH).split("/")
        if (parts.size != 2 || parts[0].isEmpty()) return null
        val index = parts[1].toIntOrNull() ?: return null
        return if (index >= 0) parts[0] to index else null
    }

    /**
     * What a page may capture, of the [resources] it asks for: the
     * microphone, for dictation, and only for the server's own pages.
     * Nothing else (the camera, protected media, MIDI) is granted.
     */
    fun capture(pageOrigin: String?, resources: Array<String>): Array<String> {
        val from = try {
            pageOrigin?.let { originOf(URI(it)) }
        } catch (_: URISyntaxException) {
            null
        }
        if (from != origin) return emptyArray()
        return resources.filter { it == AUDIO_CAPTURE }.toTypedArray()
    }

    private fun originOf(uri: URI): String? {
        val scheme = uri.scheme?.lowercase() ?: return null
        val host = uri.host?.lowercase() ?: return null
        val standard = when (scheme) {
            "http" -> 80
            "https" -> 443
            else -> return null
        }
        val port = if (uri.port == -1 || uri.port == standard) "" else ":${uri.port}"
        return "$scheme://$host$port"
    }

    companion object {
        /** Where the settings open: the overlay's address, and the old page's, which leads there. */
        private val SETTINGS = setOf("/?settings=1", "/settings")

        /** A session's page: its ID is letters, digits and hyphens. */
        private val SESSION_PAGE = Regex("/sessions/[0-9A-Za-z-]{1,64}")

        /** A task's files area: `JosephWeb.FilesController`. */
        const val FILES_PATH = "/files/"

        /** No page of the server's begins like this. */
        const val SHARE_PATH = "/.joseph-app/share/"

        /** On the server's own 502 and 503 for the editor (`JosephWeb.EditorProxy`). */
        const val EDITOR_HEADER = "x-joseph-editor"

        /** `PermissionRequest.RESOURCE_AUDIO_CAPTURE`, spelled out so this file needs no Android. */
        const val AUDIO_CAPTURE = "android.webkit.resource.AUDIO_CAPTURE"

        /** Added to the browser's name for itself, so the server can tell the app from a browser. */
        fun userAgent(browser: String, version: String): String = "$browser JosephAndroid/$version"
    }
}
