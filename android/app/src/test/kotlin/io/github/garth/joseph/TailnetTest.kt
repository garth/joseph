package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import java.net.InetAddress

class TailnetTest {
    private fun addresses(vararg text: String) = text.map { InetAddress.getByName(it) }

    @Test
    fun theTailnetAddressIsFoundAmongThePhonesOwn() {
        assertEquals(
            "100.64.0.5",
            Tailnet.address(addresses("127.0.0.1", "192.168.0.42", "fe80::1", "100.64.0.5", "fd7a:115c:a1e0::5")),
        )
        assertEquals("100.127.255.254", Tailnet.address(addresses("100.127.255.254")))
    }

    @Test
    fun withNoIpv4OneTheIpv6OneIsTaken() {
        assertEquals("fd7a:115c:a1e0:0:0:0:0:5", Tailnet.address(addresses("192.168.0.42", "fd7a:115c:a1e0::5")))
    }

    @Test
    fun aPhoneOnNoTailnetHasNone() {
        assertNull(Tailnet.address(addresses("127.0.0.1", "192.168.0.42", "10.0.0.2", "fe80::1")))
        // Just outside the range on either side.
        assertNull(Tailnet.address(addresses("100.63.255.255", "100.128.0.1", "fd7a:115c:a1e1::5")))
        assertNull(Tailnet.address(emptyList()))
    }
}
