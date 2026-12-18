package io.github.garth.joseph

import com.sun.net.httpserver.HttpServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.IOException
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.Collections

class FetchTest {
    private lateinit var own: HttpServer
    private lateinit var other: HttpServer
    private val otherAsked: MutableList<String> = Collections.synchronizedList(mutableListOf())
    private val ownCookies: MutableList<String?> = Collections.synchronizedList(mutableListOf())

    private fun start(): HttpServer =
        HttpServer.create(InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0).also { it.start() }

    private fun HttpServer.base() = "http://127.0.0.1:${address.port}"

    @Before
    fun servers() {
        own = start()
        other = start()
        other.createContext("/") { exchange ->
            otherAsked += "${exchange.requestURI} ${exchange.requestHeaders.getFirst("Cookie")}"
            exchange.sendResponseHeaders(200, 5)
            exchange.responseBody.use { it.write("other".toByteArray()) }
        }
        own.createContext("/") { exchange ->
            ownCookies += exchange.requestHeaders.getFirst("Cookie")
            val (status, location) = when (exchange.requestURI.path) {
                "/away" -> 302 to "${other.base()}/stolen"
                "/moved" -> 301 to "/files/1/data.zip?download=1"
                "/files/1/relative" -> 307 to "data.zip?download=1"
                "/loop" -> 302 to "/loop"
                "/nowhere" -> 302 to null
                else -> 200 to null
            }
            location?.let { exchange.responseHeaders.add("Location", it) }
            val body = if (status == 200) exchange.requestURI.toString().toByteArray() else ByteArray(0)
            exchange.sendResponseHeaders(status, if (body.isEmpty()) -1 else body.size.toLong())
            exchange.responseBody.use { it.write(body) }
        }
    }

    @After
    fun stop() {
        own.stop(0)
        other.stop(0)
    }

    private val login = mapOf("Cookie" to "_joseph_key=secret")

    private fun read(path: String): String {
        val connection = Fetch.open(Server(own.base()), own.base() + path, login)
        try {
            assertEquals(200, connection.responseCode)
            return connection.inputStream.use { String(it.readBytes()) }
        } finally {
            connection.disconnect()
        }
    }

    @Test
    fun `a redirect to another origin is refused, and the login never leaves`() {
        assertThrows(IOException::class.java) { read("/away") }
        assertEquals(emptyList<String>(), otherAsked)
    }

    @Test
    fun `a redirect on the server is followed, with the login`() {
        assertEquals("/files/1/data.zip?download=1", read("/moved"))
        assertEquals("/files/1/data.zip?download=1", read("/files/1/relative"))
        assertTrue(ownCookies.all { it == "_joseph_key=secret" })
    }

    @Test
    fun `a redirect that never ends, or leads nowhere, is refused`() {
        assertThrows(IOException::class.java) { read("/loop") }
        assertThrows(IOException::class.java) { read("/nowhere") }
    }

    @Test
    fun `an address that is not the server's is never asked for`() {
        assertThrows(IOException::class.java) { Fetch.open(Server(own.base()), other.base() + "/x", login) }
        assertEquals(emptyList<String>(), otherAsked)
    }
}
