package io.github.garth.joseph

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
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
    fun anAdvertisedHostIsThePhonesOwnOnlyWhenItsAddressIs() {
        val own = addresses("192.168.0.42", "100.64.0.5", "fe80::64ab:22ff:feb6:301f")
        assertTrue(Tailnet.own(InetAddress.getByName("192.168.0.42"), own))
        assertTrue(Tailnet.own(InetAddress.getByName("100.64.0.5"), own))
        // The same address written another way, as a resolver may hand it over.
        assertTrue(Tailnet.own(InetAddress.getByName("FE80:0:0:0:64AB:22FF:FEB6:301F"), own))

        // Another host on the Wi-Fi, and no host at all.
        assertFalse(Tailnet.own(InetAddress.getByName("192.168.0.77"), own))
        assertFalse(Tailnet.own(InetAddress.getByName("fe80::1"), own))
        assertFalse(Tailnet.own(null, own))
        assertFalse(Tailnet.own(InetAddress.getByName("192.168.0.42"), emptyList()))
    }

    @Test
    fun aPhoneOnNoTailnetHasNone() {
        assertNull(Tailnet.address(addresses("127.0.0.1", "192.168.0.42", "10.0.0.2", "fe80::1")))
        // Just outside the range on either side.
        assertNull(Tailnet.address(addresses("100.63.255.255", "100.128.0.1", "fd7a:115c:a1e1::5")))
        assertNull(Tailnet.address(emptyList()))
    }
}
