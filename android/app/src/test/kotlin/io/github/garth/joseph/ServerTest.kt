package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class ServerTest {
    @Test
    fun aPressOpensThePagesANotificationIsAbout() {
        val server = Server("https://joseph.example")
        assertEquals("https://joseph.example/", server.notificationPage("/"))
        assertEquals("https://joseph.example/settings", server.notificationPage("/settings"))
        assertEquals("https://joseph.example/?settings=1", server.notificationPage("/?settings=1"))
        assertEquals(
            "https://joseph.example/sessions/0b0e4f0a-58a5-4a39-9a4d-3d6a0a5e8c11",
            server.notificationPage("/sessions/0b0e4f0a-58a5-4a39-9a4d-3d6a0a5e8c11"),
        )
    }

    @Test
    fun aPressOpensNothingElse() {
        val server = Server("https://joseph.example")
        for (path in listOf(
            null,
            "",
            "//elsewhere.example/",
            "https://elsewhere.example/",
            "/login/link/abc",
            "/logout",
            "/files/abc/page.html",
            "/sessions/abc/../../settings",
            "/sessions/abc?x=1",
            "/?settings=1&x=1",
            "/?usage=1",
            "/sessions/",
            "/vscode/",
            "javascript:alert(1)",
            "settings",
        )) {
            assertNull(path, server.notificationPage(path))
        }
    }

    private val server = Server("https://joseph.example")

    @Test
    fun `the app opens on the server's first page`() {
        assertEquals("https://joseph.example/", server.start)
        assertEquals("https://joseph.example/", Server("https://joseph.example/").start)
    }

    @Test
    fun `the origin leaves out a port that is the scheme's own`() {
        assertEquals("https://joseph.example", Server("https://Joseph.Example:443/").origin)
        assertEquals("https://joseph.example:8443", Server("https://joseph.example:8443").origin)
        assertEquals("http://localhost:4000", Server("http://localhost:4000").origin)
    }

    @Test
    fun `an address that is not a web address is refused`() {
        assertThrows(IllegalArgumentException::class.java) { Server("joseph.example") }
        assertThrows(IllegalArgumentException::class.java) { Server("ftp://joseph.example") }
    }

    @Test
    fun `the server's own pages stay in the app`() {
        assertEquals(Destination.APP, server.destination("https://joseph.example/"))
        assertEquals(Destination.APP, server.destination("https://joseph.example/sessions/1?page=2#log"))
        assertEquals(Destination.APP, server.destination("https://JOSEPH.example:443/history/3"))
        assertEquals(Destination.APP, server.destination("https://joseph.example/vscode/?folder=/x"))
        assertEquals(Destination.APP, server.destination("https://joseph.example/documents/1/notes.md"))
        // Only the path's beginning makes a task's file.
        assertEquals(Destination.APP, server.destination("https://joseph.example/sessions/1?next=/files/1/a.html"))
        assertEquals(Destination.APP, server.destination("https://joseph.example/filesx/1"))
    }

    @Test
    fun `a task's files open in the browser`() {
        assertEquals(Destination.OUTSIDE, server.destination("https://joseph.example/files/1/report.html"))
        assertEquals(Destination.OUTSIDE, server.destination("https://JOSEPH.example:443/files/1/report.pdf#page=2"))
        assertEquals(Destination.OUTSIDE, server.destination("https://joseph.example/files/1/a.html?x=download=1"))
        assertEquals(Destination.OUTSIDE, server.destination("https://joseph.example/sessions/../files/1/a.html"))
    }

    @Test
    fun `a task's files are found by the path the server routes, not the path as written`() {
        // The server decodes each segment and skips empty ones before routing.
        for (link in listOf(
            "https://joseph.example/%66iles/1/report.html",
            "https://joseph.example/%66%69%6C%65%73/1/report.html",
            "https://joseph.example//files/1/report.html",
            "https://joseph.example/./files/1/report.html",
            "https://joseph.example/x/%2e%2e/files/1/report.html",
            "https://joseph.example/x/.%2E/files/1/report.html",
            "https://joseph.example/files",
        )) {
            assertEquals(link, Destination.OUTSIDE, server.destination(link))
        }
        // A slash written as %2F stays inside its segment there.
        assertEquals(Destination.APP, server.destination("https://joseph.example/%66iles%2F1/report.html"))
        assertEquals(Destination.APP, server.destination("https://joseph.example/FILES/1/report.html"))
    }

    @Test
    fun `a task's file asked for as a download stays, for the app to save`() {
        assertEquals(Destination.APP, server.destination("https://joseph.example/files/1/data.zip?download=1"))
        assertEquals(Destination.APP, server.destination("https://joseph.example/files/1/data.zip?a=b&download=1"))
    }

    @Test
    fun `a download is any query the server reads a download value from`() {
        // FilesController makes a download of any `download` parameter,
        // whatever its value, once Plug has decoded the query.
        for (query in listOf(
            "download=%31",
            "%64ownload=1",
            "download",
            "download=",
            "download=0",
            "download%5B%5D=1",
            "a=1&download=1&download=0",
        )) {
            assertEquals(query, Destination.APP, server.destination("https://joseph.example/files/1/data.zip?$query"))
        }
        for (query in listOf("xdownload=1", "download+=1", "a=1;download=1", "downloads=1", "dl=1")) {
            assertEquals(query, Destination.OUTSIDE, server.destination("https://joseph.example/files/1/a.html?$query"))
        }
    }

    @Test
    fun `the server's addresses are the server's own, files and all`() {
        assertTrue(server.own("https://joseph.example/"))
        assertTrue(server.own("https://Joseph.Example:443/files/1/data.zip?download=1"))
        assertFalse(server.own("https://example.org/files/1/data.zip"))
        assertFalse(server.own("http://joseph.example/"))
        assertFalse(server.own("mailto:someone@joseph.example"))
        assertFalse(server.own("not a link"))
    }

    @Test
    fun `any other web page goes to the browser`() {
        assertEquals(Destination.OUTSIDE, server.destination("https://example.org/"))
        // The same host by another scheme or port is another place.
        assertEquals(Destination.OUTSIDE, server.destination("http://joseph.example/"))
        assertEquals(Destination.OUTSIDE, server.destination("https://joseph.example:8443/"))
        // A host that only begins or ends like the server's.
        assertEquals(Destination.OUTSIDE, server.destination("https://joseph.example.evil.test/"))
        assertEquals(Destination.OUTSIDE, server.destination("https://notjoseph.example/"))
        assertEquals(Destination.OUTSIDE, server.destination("https://joseph.example@evil.test/"))
    }

    @Test
    fun `links for other apps are handed over`() {
        assertEquals(Destination.OUTSIDE, server.destination("mailto:someone@example.org"))
        assertEquals(Destination.OUTSIDE, server.destination("tel:+441234567890"))
        assertEquals(Destination.OUTSIDE, server.destination("MAILTO:someone@example.org"))
        assertEquals(Destination.OUTSIDE, server.destination("sms:+441234567890"))
        assertEquals(Destination.OUTSIDE, server.destination("geo:51.5,-0.1"))
    }

    @Test
    fun `intent links go to the system, never into the app`() {
        assertEquals(Destination.INTENT, server.destination("intent://scan/#Intent;scheme=zxing;end"))
        assertEquals(
            Destination.INTENT,
            server.destination("intent://joseph.example/#Intent;scheme=https;S.browser_fallback_url=https%3A%2F%2Fexample.org;end"),
        )
    }

    @Test
    fun `everything else is dropped`() {
        assertEquals(Destination.NOWHERE, server.destination("javascript:alert(1)"))
        assertEquals(Destination.NOWHERE, server.destination("file:///data/data/app/cookies"))
        assertEquals(Destination.NOWHERE, server.destination("data:text/html,<b>hi</b>"))
        assertEquals(Destination.NOWHERE, server.destination("blob:https://joseph.example/1"))
        assertEquals(Destination.NOWHERE, server.destination("about:blank"))
        assertEquals(Destination.NOWHERE, server.destination("content://media/external/file/1"))
        assertEquals(Destination.NOWHERE, server.destination("not a link"))
        assertEquals(Destination.NOWHERE, server.destination(""))
    }

    @Test
    fun `a shared file's address is read back as its share and place`() {
        val url = server.shareUrl("abc123", 2)
        assertEquals("https://joseph.example/.joseph-app/share/abc123/2", url)
        assertEquals("abc123" to 2, server.shareRequest("/.joseph-app/share/abc123/2"))
    }

    @Test
    fun `no other path is a shared file's`() {
        assertNull(server.shareRequest(null))
        assertNull(server.shareRequest("/"))
        assertNull(server.shareRequest("/files/abc123/2"))
        assertNull(server.shareRequest("/.joseph-app/share/abc123"))
        assertNull(server.shareRequest("/.joseph-app/share/abc123/two"))
        assertNull(server.shareRequest("/.joseph-app/share/abc123/-1"))
        assertNull(server.shareRequest("/.joseph-app/share//0"))
        assertNull(server.shareRequest("/.joseph-app/share/abc123/0/extra"))
    }

    @Test
    fun `the server's own word about the editor is told from a proxy's about the server`() {
        assertTrue(server.editorAnswer(mapOf("x-joseph-editor" to "restarting")))
        assertTrue(server.editorAnswer(mapOf("Content-Type" to "text/html", "X-Joseph-Editor" to "not-answering")))
        assertFalse(server.editorAnswer(mapOf("content-type" to "text/html", "server" to "nginx")))
        assertFalse(server.editorAnswer(emptyMap()))
        assertFalse(server.editorAnswer(null))
    }

    @Test
    fun `the app adds its name to the browser's`() {
        assertEquals(
            "Mozilla/5.0 (Linux; Android 17) Chrome/140.0 Mobile Safari/537.36 JosephAndroid/0.1.0",
            Server.userAgent("Mozilla/5.0 (Linux; Android 17) Chrome/140.0 Mobile Safari/537.36", "0.1.0"),
        )
    }

    @Test
    fun `only the server's own pages may use the microphone`() {
        val audio = Server.AUDIO_CAPTURE

        assertEquals(listOf(audio), server.capture("https://joseph.example/", arrayOf(audio)).toList())
        assertEquals(listOf(audio), server.capture("https://Joseph.Example:443", arrayOf(audio)).toList())
        assertRefusedElsewhere(audio)
    }

    @Test
    fun `only the server's own pages may use the camera`() {
        val video = Server.VIDEO_CAPTURE

        assertEquals(listOf(video), server.capture("https://joseph.example/", arrayOf(video)).toList())
        assertEquals(listOf(video), server.capture("https://Joseph.Example:443", arrayOf(video)).toList())
        assertRefusedElsewhere(video)
    }

    @Test
    fun `the camera comes only to a page that asks for it alone, and nothing else is granted`() {
        val audio = Server.AUDIO_CAPTURE
        val video = Server.VIDEO_CAPTURE
        val media = "android.webkit.resource.PROTECTED_MEDIA_ID"
        val midi = "android.webkit.resource.MIDI_SYSEX"

        assertEquals(listOf(audio), server.capture("https://joseph.example/", arrayOf(audio, video)).toList())
        assertEquals(emptyList<String>(), server.capture("https://joseph.example/", arrayOf(video, media)).toList())
        assertEquals(emptyList<String>(), server.capture("https://joseph.example/", arrayOf(media, midi)).toList())
        assertEquals(emptyList<String>(), server.capture("https://joseph.example/", emptyArray()).toList())
    }

    private fun assertRefusedElsewhere(resource: String) {
        val others = listOf(
            "https://elsewhere.example/",
            "https://joseph.example.evil.example/",
            "https://joseph.example:8443/",
            "http://joseph.example/",
            "not a uri",
            null,
        )
        for (origin in others) {
            assertEquals(origin, emptyList<String>(), server.capture(origin, arrayOf(resource)).toList())
        }
    }
}
