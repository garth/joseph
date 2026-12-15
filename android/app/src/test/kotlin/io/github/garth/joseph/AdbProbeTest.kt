package io.github.garth.joseph

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.net.InetAddress
import java.net.ServerSocket
import kotlin.concurrent.thread

class AdbProbeTest {
    // Something that listens on a port of its own and answers the first
    // connection with [answer], after reading what the client said.
    private fun listener(answer: ByteArray?, heard: (ByteArray) -> Unit = {}): ServerSocket {
        val server = ServerSocket(0, 1, InetAddress.getLoopbackAddress())
        thread(isDaemon = true) {
            try {
                server.accept().use { socket ->
                    val said = ByteArray(31)
                    var read = 0
                    while (read < said.size) {
                        val more = socket.getInputStream().read(said, read, said.size - read)
                        if (more < 0) break
                        read += more
                    }
                    heard(said.copyOf(read))
                    if (answer != null) {
                        socket.getOutputStream().write(answer)
                        socket.getOutputStream().flush()
                    } else {
                        Thread.sleep(1_000)
                    }
                }
            } catch (_: Exception) {
            }
        }
        return server
    }

    @Test
    fun theOpeningMessageIsAnAdbClients() {
        val hello = AdbProbe.hello()
        assertEquals(31, hello.size)
        assertEquals("CNXN", String(hello, 0, 4, Charsets.US_ASCII))
        // The version, little-endian, and the payload at the end.
        assertArrayEquals(byteArrayOf(1, 0, 0, 1), hello.copyOfRange(4, 8))
        assertEquals("host::\u0000", String(hello, 24, 7, Charsets.US_ASCII))
        // The last word of the header is the command with every bit turned.
        assertArrayEquals(byteArrayOf(0xbc.toByte(), 0xb1.toByte(), 0xa7.toByte(), 0xb1.toByte()), hello.copyOfRange(20, 24))
    }

    @Test
    fun aDaemonBehindWirelessDebuggingAsksForTls() {
        var said = ByteArray(0)
        listener("STLS".toByteArray() + ByteArray(20)) { said = it }.use { server ->
            assertEquals(AdbProbe.TLS, AdbProbe.kind("127.0.0.1", server.localPort))
        }
        assertArrayEquals(AdbProbe.hello(), said)
    }

    @Test
    fun aDaemonOnAPlainPortAsksWhoIsThere() {
        listener("AUTH".toByteArray() + ByteArray(20)).use { server ->
            assertEquals(AdbProbe.TCP, AdbProbe.kind("127.0.0.1", server.localPort))
        }
        listener("CNXN".toByteArray() + ByteArray(20)).use { server ->
            assertEquals(AdbProbe.TCP, AdbProbe.kind("127.0.0.1", server.localPort))
        }
    }

    @Test
    fun whatIsNotAdbIsNotTakenForIt() {
        listener("HTTP/1.1 400 Bad Request\r\n\r\n".toByteArray()).use { server ->
            assertNull(AdbProbe.kind("127.0.0.1", server.localPort))
        }
        // It answers too little, or nothing in time.
        listener("ST".toByteArray()).use { server ->
            assertNull(AdbProbe.kind("127.0.0.1", server.localPort, timeout = 200))
        }
        listener(null).use { server ->
            assertNull(AdbProbe.kind("127.0.0.1", server.localPort, timeout = 200))
        }
    }

    @Test
    fun aPortNothingListensOnIsNone() {
        val port = ServerSocket(0, 1, InetAddress.getLoopbackAddress()).use { it.localPort }
        assertNull(AdbProbe.kind("127.0.0.1", port, timeout = 200))
    }
}
