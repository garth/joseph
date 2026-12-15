package io.github.garth.joseph

import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Tells whether adb's daemon listens on a port, by saying to it what an
 * adb client says first and reading how it answers. Nothing here needs
 * Android, so it is tested on its own.
 *
 * A client opens with a `CNXN` message. A daemon that takes plain
 * connections (`adb tcpip`, or a fixed port) answers with `AUTH` or
 * `CNXN`. One behind Wireless debugging answers `STLS`, which asks for
 * TLS. Anything else on the port says nothing a client knows. The probe
 * stops there: it proves nothing to the daemon and is given no access.
 */
object AdbProbe {
    /** A daemon that takes plain connections: `adb tcpip` or a fixed port. */
    const val TCP = "tcp"

    /** A daemon behind Wireless debugging, which speaks TLS. */
    const val TLS = "tls"

    /**
     * What listens at [host] and [port]: [TCP], [TLS], or null when
     * nothing answers within [timeout] milliseconds or what answers is not
     * adb.
     */
    fun kind(host: String, port: Int, timeout: Int = 500): String? = try {
        Socket().use { socket ->
            socket.connect(InetSocketAddress(host, port), timeout)
            socket.soTimeout = timeout
            socket.getOutputStream().apply {
                write(hello())
                flush()
            }
            val answer = ByteArray(4)
            var read = 0
            while (read < answer.size) {
                val more = socket.getInputStream().read(answer, read, answer.size - read)
                if (more < 0) break
                read += more
            }
            if (read < answer.size) null else kindOf(String(answer, Charsets.US_ASCII))
        }
    } catch (_: IOException) {
        null
    }

    /** What a daemon's first four bytes say of it. */
    fun kindOf(command: String): String? = when (command) {
        "STLS" -> TLS
        "AUTH", "CNXN" -> TCP
        else -> null
    }

    /** An adb client's opening message: a 24-byte header and `host::`. */
    fun hello(): ByteArray {
        val payload = "host::\u0000".toByteArray(Charsets.US_ASCII)
        val command = 0x4e584e43 // "CNXN", little-endian
        return ByteBuffer.allocate(24 + payload.size).order(ByteOrder.LITTLE_ENDIAN)
            .putInt(command)
            .putInt(0x01000001) // the protocol's version
            .putInt(256 * 1024) // the largest message the client takes
            .putInt(payload.size)
            .putInt(payload.sumOf { it.toInt() and 0xff })
            .putInt(command xor -1)
            .put(payload)
            .array()
    }
}
