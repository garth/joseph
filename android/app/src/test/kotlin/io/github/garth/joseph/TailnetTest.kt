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
            "100.99.0.5",
            Tailnet.address(addresses("127.0.0.1", "192.0.2.42", "fe80::1", "100.99.0.5", "fd7a:115c:a1e0::99:5")),
        )
        assertEquals("100.127.255.254", Tailnet.address(addresses("100.127.255.254")))
    }

    @Test
    fun withNoIpv4OneTheIpv6OneIsTaken() {
        assertEquals("fd7a:115c:a1e0:0:0:0:99:5", Tailnet.address(addresses("192.0.2.42", "fd7a:115c:a1e0::99:5")))
    }

    @Test
    fun anAdvertisedHostIsThePhonesOwnOnlyWhenItsAddressIs() {
        val own = addresses("192.0.2.42", "100.99.0.5", "fe80::200:5eff:fe00:5301")
        assertTrue(Tailnet.own(InetAddress.getByName("192.0.2.42"), own))
        assertTrue(Tailnet.own(InetAddress.getByName("100.99.0.5"), own))
        // The same address written another way, as a resolver may hand it over.
        assertTrue(Tailnet.own(InetAddress.getByName("FE80:0:0:0:200:5EFF:FE00:5301"), own))

        // Another host on the Wi-Fi, and no host at all.
        assertFalse(Tailnet.own(InetAddress.getByName("192.0.2.77"), own))
        assertFalse(Tailnet.own(InetAddress.getByName("fe80::1"), own))
        assertFalse(Tailnet.own(null, own))
        assertFalse(Tailnet.own(InetAddress.getByName("192.0.2.42"), emptyList()))
    }

    @Test
    fun aPhoneOnNoTailnetHasNone() {
        assertNull(Tailnet.address(addresses("127.0.0.1", "192.0.2.42", "10.0.0.2", "fe80::1")))
        // Just outside the range on either side.
        assertNull(Tailnet.address(addresses("100.63.255.255", "100.128.0.1", "fd7a:115c:a1e1::5")))
        assertNull(Tailnet.address(emptyList()))
    }
}
