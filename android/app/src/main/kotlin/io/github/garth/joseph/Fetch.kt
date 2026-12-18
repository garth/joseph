package io.github.garth.joseph

import java.io.IOException
import java.net.HttpURLConnection
import java.net.URI
import java.net.URISyntaxException
import java.net.URL

/**
 * Asks the server for one of its own addresses, for [Downloads], with the
 * app's login in [headers].
 *
 * A redirect is followed only while it stays on the server. The system's
 * own following would carry the login, which is sent as a header, to
 * whatever address the answer names, and save that address's file as
 * the server's.
 */
object Fetch {
    const val MAX_REDIRECTS = 5

    private val REDIRECTS = setOf(301, 302, 303, 307, 308)

    fun open(
        server: Server,
        url: String,
        headers: Map<String, String>,
        connect: (URL) -> HttpURLConnection = { it.openConnection() as HttpURLConnection },
    ): HttpURLConnection {
        var address = url
        repeat(MAX_REDIRECTS + 1) {
            if (!server.own(address)) throw IOException("not the server's address: $address")
            val connection = connect(URL(address))
            connection.instanceFollowRedirects = false
            headers.forEach { (name, value) -> connection.setRequestProperty(name, value) }
            val status = try {
                connection.responseCode
            } catch (error: IOException) {
                connection.disconnect()
                throw error
            }
            if (status !in REDIRECTS) return connection
            val location = connection.getHeaderField("Location")
            connection.disconnect()
            address = try {
                URI(address).resolve(location ?: throw IOException("a redirect with no address")).toString()
            } catch (_: URISyntaxException) {
                throw IOException("a redirect to an address that cannot be read: $location")
            } catch (_: IllegalArgumentException) {
                throw IOException("a redirect to an address that cannot be read: $location")
            }
        }
        throw IOException("more than $MAX_REDIRECTS redirects")
    }
}
