package io.github.garth.joseph

import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress

/**
 * Finds the phone's address on the tailnet among its addresses: the one
 * Tailscale or Headscale gave its VPN interface, which is where the
 * server reaches the phone. Nothing here needs Android.
 */
object Tailnet {
    /**
     * The first of [addresses] in the range tailnets use, 100.64.0.0/10,
     * or failing that in fd7a:115c:a1e0::/48, as text. Null when the
     * phone is on no tailnet.
     */
    fun address(addresses: List<InetAddress>): String? {
        val v4 = addresses.filterIsInstance<Inet4Address>().firstOrNull { address ->
            val bytes = address.address
            (bytes[0].toInt() and 0xff) == 100 && (bytes[1].toInt() and 0xc0) == 64
        }
        val found = v4 ?: addresses.filterIsInstance<Inet6Address>().firstOrNull { address ->
            val bytes = address.address
            PREFIX.indices.all { bytes[it] == PREFIX[it] }
        }
        // An IPv6 address may carry the interface's name after a %.
        return found?.hostAddress?.substringBefore('%')
    }

    /**
     * Whether [host] is one of the phone's [own] addresses. The two are
     * compared as addresses, by their bytes, since the same IPv6 address
     * can be written with and without the name of an interface after it.
     */
    fun own(host: InetAddress?, own: List<InetAddress>): Boolean {
        val bytes = host?.address ?: return false
        return own.any { it.address.contentEquals(bytes) }
    }

    private val PREFIX = byteArrayOf(0xfd.toByte(), 0x7a, 0x11, 0x5c, 0xa1.toByte(), 0xe0.toByte())
}
