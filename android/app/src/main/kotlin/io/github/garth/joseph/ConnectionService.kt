package io.github.garth.joseph

import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.text.DateFormat
import java.util.Date
import java.util.concurrent.TimeUnit

/**
 * Keeps the app's own connection to the server open while the app is
 * closed: one websocket (`JosephWeb.AppSocket` on the server), held by a
 * foreground service, which Android lets run and shows as a permanent
 * notification.
 *
 * The app proves who it is on each connection by signing the server's
 * challenge with its key ([Identity]). A close that says the key was
 * refused ([Protocol.REFUSED]) means the device was logged out or the
 * key replaced: the app forgets the key and the service stops. Anything
 * else is a network that went or a server that restarted, and the
 * service tries again, at once when Android says a network has come and
 * otherwise after [Backoff]'s waits.
 *
 * Staying connected costs the phone no timer of its own. The server
 * sends the keep-alive pings, and an arriving packet wakes a sleeping
 * phone. The app's own pings ([PING_SECONDS]) are there to notice a
 * connection that has died without a word, and a sleeping phone sends
 * them late, when something else has woken it.
 *
 * Whom the websocket trusts is the app's network security configuration,
 * as for the pages: the server's CA and no other.
 */
class ConnectionService : Service() {
    private val server = Server(BuildConfig.SERVER_URL)
    private val main = Handler(Looper.getMainLooper())
    private val backoff = Backoff()
    private lateinit var identity: Identity

    private val client: OkHttpClient by lazy {
        OkHttpClient.Builder()
            .connectTimeout(20, TimeUnit.SECONDS)
            .pingInterval(PING_SECONDS, TimeUnit.SECONDS)
            .build()
    }

    /** Whether Android let the service go to the foreground, without which it does not run. */
    private var foreground = false

    /** The websocket in use, and its number: what an earlier one says is ignored. */
    private var socket: WebSocket? = null
    private var generation = 0

    private val retry = Runnable { connect() }

    private val networks = object : ConnectivityManager.NetworkCallback() {
        // A network has come, or another has taken over: a wait that was
        // under way is cut short.
        override fun onAvailable(network: Network) {
            main.post {
                if (Connection.state == Connection.State.WAITING) {
                    backoff.reset()
                    main.removeCallbacks(retry)
                    connect()
                }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        identity = Identity(this)
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL, getString(R.string.connection_channel), NotificationManager.IMPORTANCE_LOW).apply {
                description = getString(R.string.connection_channel_about)
                setShowBadge(false)
            }
        )
        // Android stops a service that was started as a foreground one and
        // does not say so within a few seconds, so this comes first.
        foreground = try {
            startForeground(NOTIFICATION, notification(), ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            true
        } catch (_: ForegroundServiceStartNotAllowedException) {
            // Android started the service again by itself, after stopping
            // the app for memory, and does not let an app that is in the
            // background and not left out of battery optimisation go to
            // the foreground. The connection waits for the app to be
            // opened, which starts it.
            Log.i(TAG, "Android did not let the connection start in the background")
            false
        }
        Connection.listen(redraw)
        getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(networks)
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (!foreground || !identity.enrolled) {
            stopSelf()
            return START_NOT_STICKY
        }
        if (socket == null && Connection.state != Connection.State.WAITING) connect()
        // Started again by Android if it had to stop the app for memory.
        return START_STICKY
    }

    override fun onDestroy() {
        getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(networks)
        main.removeCallbacks(retry)
        generation++
        socket?.close(1000, null)
        socket = null
        Connection.unlisten(redraw)
        Connection.set(Connection.State.OFF)
        super.onDestroy()
    }

    private fun connect() {
        val device = identity.device
        if (device == null) {
            stopSelf()
            return
        }
        val number = ++generation
        Connection.set(Connection.State.CONNECTING)
        // No Origin header is sent: the server refuses a request that has
        // one, since only a browser does.
        val request = Request.Builder()
            .url(Protocol.address(server.origin))
            .header("User-Agent", "JosephAndroid/${BuildConfig.VERSION_NAME}")
            .build()
        socket = client.newWebSocket(request, Listener(number, device))
    }

    // Called on OkHttp's own threads.
    private inner class Listener(private val number: Int, private val device: String) : WebSocketListener() {
        override fun onMessage(webSocket: WebSocket, text: String) {
            when (val message = Protocol.read(text)) {
                is Protocol.Message.Challenge -> {
                    val signature = identity.sign(Protocol.signed(device, message.nonce))
                    if (signature == null) {
                        // The key has gone, which ends it, or the Keystore
                        // would not sign this once, which does not.
                        webSocket.close(1000, null)
                        main.post { ended(number, if (identity.enrolled) null else Protocol.REFUSED) }
                    } else {
                        webSocket.send(Protocol.auth(device, signature, BuildConfig.VERSION_NAME))
                    }
                }
                Protocol.Message.Ready -> main.post {
                    if (number == generation) {
                        backoff.reset()
                        Connection.set(Connection.State.CONNECTED)
                    }
                }
                Protocol.Message.Other -> Unit
            }
        }

        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            webSocket.close(1000, null)
        }

        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
            main.post { ended(number, code) }
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            // The reason names no secret: there is none on this connection.
            Log.i(TAG, "The connection to the server failed: ${t.javaClass.simpleName}")
            main.post { ended(number, null) }
        }
    }

    // The websocket numbered [number] has ended, with the server's close
    // code if it gave one.
    private fun ended(number: Int, code: Int?) {
        if (number != generation) return
        socket = null
        when (Protocol.after(code)) {
            Protocol.After.FORGET -> {
                Log.i(TAG, "The server refused this app's key, so it is forgotten")
                identity.forget()
                Connection.set(Connection.State.OFF)
                stopSelf()
            }
            Protocol.After.RETRY -> {
                Connection.set(Connection.State.WAITING)
                main.removeCallbacks(retry)
                main.postDelayed(retry, backoff.next())
            }
        }
    }

    private val redraw: () -> Unit = {
        main.post {
            if (Connection.state != Connection.State.OFF) {
                getSystemService(NotificationManager::class.java).notify(NOTIFICATION, notification())
            }
        }
    }

    private fun notification(): Notification {
        val text = when (Connection.state) {
            Connection.State.CONNECTED -> getString(R.string.connection_connected)
            Connection.State.WAITING ->
                if (Connection.lostAt > 0) {
                    val time = DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(Connection.lostAt))
                    getString(R.string.connection_lost, time)
                } else {
                    getString(R.string.connection_connecting)
                }
            else -> getString(R.string.connection_connecting)
        }
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return Notification.Builder(this, CHANNEL)
            .setSmallIcon(R.drawable.ic_stat_joseph)
            .setContentTitle(text)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setCategory(Notification.CATEGORY_SERVICE)
            .build()
    }

    companion object {
        private const val TAG = "JosephConnection"
        private const val CHANNEL = "connection"
        private const val NOTIFICATION = 1

        /**
         * How often the app pings, to notice a dead connection. The server
         * pings more often, which is what keeps the connection open.
         */
        private const val PING_SECONDS = 90L

        /** Starts the service if the app is enrolled. Does nothing otherwise. */
        fun start(context: Context) {
            if (!Identity(context).enrolled) return
            context.startForegroundService(Intent(context, ConnectionService::class.java))
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, ConnectionService::class.java))
        }
    }
}
