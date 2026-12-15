package io.github.garth.joseph

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import java.net.InetAddress
import java.net.NetworkInterface
import java.net.SocketException
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Finds where adb is reached on this phone, for the server to connect to
 * without anyone looking it up (`Joseph.Phone.Adb` on the server).
 *
 * Wireless debugging listens on a port Android picks anew each time it
 * is switched on. The calls that give the port are for system apps
 * alone, so the app finds it as `adb mdns` does: the phone advertises the
 * port on its Wi-Fi as `_adb-tls-connect._tcp`, and the app browses for
 * that and keeps the advertisement that is the phone's own. It then
 * asks the port itself whether adb answers there ([AdbProbe]). A fixed
 * port, 5555, is asked first, since a phone set up with one needs no
 * browsing.
 *
 * The app only looks. It switches no debugging on or off and connects to
 * nothing.
 */
class AdbFinder(context: Context) {
    private val nsd = context.getSystemService(NsdManager::class.java)

    /** Where adb is: the phone's tailnet address, the port and its kind. No port when none was found. */
    data class Found(val address: String?, val port: Int?, val kind: String?)

    /** Looks, which can take a few seconds. Not for the main thread. */
    fun find(): Found {
        val own = ownAddresses()
        val address = Tailnet.address(own)

        AdbProbe.kind(LOOPBACK, FIXED_PORT)?.let { return Found(address, FIXED_PORT, it) }

        for (port in advertised(own)) {
            AdbProbe.kind(LOOPBACK, port)?.let { return Found(address, port, it) }
        }
        return Found(address, null, null)
    }

    private fun ownAddresses(): List<InetAddress> = try {
        NetworkInterface.getNetworkInterfaces()?.toList().orEmpty().flatMap { it.inetAddresses.toList() }
    } catch (_: SocketException) {
        emptyList()
    }

    // The ports of the Wireless debugging advertisements that are this
    // phone's own, found within a few seconds of browsing.
    @Suppress("DEPRECATION")
    private fun advertised(own: List<InetAddress>): List<Int> {
        val ports = CopyOnWriteArrayList<Int>()
        val found = CountDownLatch(1)

        val resolver = object : NsdManager.ResolveListener {
            override fun onResolveFailed(info: NsdServiceInfo, error: Int) = Unit

            override fun onServiceResolved(info: NsdServiceInfo) {
                if (own.any { it.hostAddress == info.host?.hostAddress }) {
                    ports += info.port
                    found.countDown()
                }
            }
        }
        val browser = object : NsdManager.DiscoveryListener {
            override fun onStartDiscoveryFailed(type: String, error: Int) = found.countDown()
            override fun onStopDiscoveryFailed(type: String, error: Int) = Unit
            override fun onDiscoveryStarted(type: String) = Unit
            override fun onDiscoveryStopped(type: String) = Unit
            override fun onServiceLost(info: NsdServiceInfo) = Unit

            override fun onServiceFound(info: NsdServiceInfo) {
                try {
                    nsd.resolveService(info, resolver)
                } catch (_: IllegalArgumentException) {
                    // Another advertisement is being resolved with this listener.
                }
            }
        }

        try {
            nsd.discoverServices(SERVICE, NsdManager.PROTOCOL_DNS_SD, browser)
        } catch (_: RuntimeException) {
            return emptyList()
        }
        try {
            found.await(BROWSE_SECONDS, TimeUnit.SECONDS)
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        } finally {
            try {
                nsd.stopServiceDiscovery(browser)
            } catch (_: RuntimeException) {
                // It never started.
            }
        }
        return ports.distinct()
    }

    private companion object {
        const val LOOPBACK = "127.0.0.1"
        const val FIXED_PORT = 5555
        const val SERVICE = "_adb-tls-connect._tcp"
        const val BROWSE_SECONDS = 3L
    }
}
