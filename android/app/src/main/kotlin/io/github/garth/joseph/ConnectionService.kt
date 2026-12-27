package io.github.garth.joseph

import android.app.ForegroundServiceStartNotAllowedException
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import java.text.DateFormat
import java.util.Date
import java.util.concurrent.Executors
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
 * otherwise after [Backoff]'s waits. When Android moves the phone to
 * another network while the connection looks open, the service opens a
 * new one, since the old one may lead nowhere.
 *
 * Over the connection the server sends the notifications to show and to
 * clear ([Notices]), and the service acknowledges each. The service
 * tells the server where adb is reached on the phone ([AdbFinder]): when
 * it connects, when the network changes, when the phone is unlocked, and
 * when the server asks. And when the user has let it, it answers the
 * server's request for where the phone is ([Locator], [Where]), or about
 * where, for a weather question ([Nearby]). It also
 * tells the server how the screen lock stands, with the public half of
 * the key that works only while the phone is unlocked ([UnlockKey]), so
 * that the server can ask for proof of an unlock ([UnlockProof]).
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
    private lateinit var notices: Notices
    private lateinit var adb: AdbFinder
    private lateinit var where: Where
    private lateinit var locator: Locator
    private lateinit var nearby: Nearby
    private val unlockKey = UnlockKey()

    /** Making the unlock key can take a second, so it is done on a thread of its own. */
    private val keys = Executors.newSingleThreadExecutor()

    /** What the server was last told of the screen lock on the connection in use. */
    private var toldLock: String? = null

    /** Looking for adb takes seconds, so it has a thread of its own, one look at a time. */
    private val looking = Executors.newSingleThreadExecutor()

    /** What the server was last told of adb on the connection in use, so that it is told again only of a change. */
    private var told: AdbFinder.Found? = null

    /** Whether a look for adb is under way, and whether what it finds is to be sent whatever it is. */
    private var lookingNow = false
    private var tellWhatever = false

    // The phone was unlocked. Wireless debugging is often switched on just
    // after, and Android says nothing of that itself. A screen lock that
    // was set or removed is told then too.
    private val unlocked = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            tellAdb(always = false)
            tellLock()
        }
    }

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

    /** The network Android last said the phone uses, to tell a change from a repeat. */
    private var network: Network? = null

    private val networks = object : ConnectivityManager.NetworkCallback() {
        // A network has come, or another has taken over. A wait that was
        // under way is cut short. A connection that looks open was made
        // over the network before, and may be going nowhere now, so it is
        // replaced. The first call only says which network there is.
        override fun onAvailable(available: Network) {
            main.post {
                val changed = network != null && network != available
                network = available
                when (Connection.state) {
                    Connection.State.WAITING -> {
                        backoff.reset()
                        main.removeCallbacks(retry)
                        connect()
                    }
                    // The new connection says where adb is once it is open.
                    Connection.State.CONNECTED, Connection.State.CONNECTING -> if (changed) {
                        backoff.reset()
                        connect()
                    }
                    Connection.State.OFF -> Unit
                }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        identity = Identity(this)
        notices = Notices(this).apply { prepare() }
        adb = AdbFinder(this)
        where = Where(this, notices)
        locator = Locator(where, where, System::currentTimeMillis)
        nearby = Nearby(where, leave, System::currentTimeMillis)
        registerReceiver(unlocked, IntentFilter(Intent.ACTION_USER_PRESENT), Context.RECEIVER_NOT_EXPORTED)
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
        // The activity starts the service again when a switch of the
        // phone's has changed, so that the server hears of it.
        if (intent?.action == ACTION_STATE) {
            tellWhere()
            tellLock()
        }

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
        unregisterReceiver(unlocked)
        looking.shutdownNow()
        keys.shutdownNow()
        // Android stops looking for where the phone is, and nobody is answered.
        locator.stop()
        nearby.off()
        main.removeCallbacks(retry)
        generation++
        socket?.close(1000, null)
        socket = null
        Connection.unlisten(redraw)
        Connection.set(Connection.State.OFF)
        super.onDestroy()
    }

    private fun connect() {
        if (!identity.enrolled) {
            stopSelf()
            return
        }
        // Whatever the websocket before this one says from now on is ignored.
        socket?.cancel()
        val number = ++generation
        Connection.set(Connection.State.CONNECTING)
        // No Origin header is sent: the server refuses a request that has
        // one, since only a browser does.
        val request = Request.Builder()
            .url(Protocol.address(server.origin))
            .header("User-Agent", "JosephAndroid/${BuildConfig.VERSION_NAME}")
            .build()
        socket = client.newWebSocket(request, Listener(number))
    }

    // Called on OkHttp's own threads.
    private inner class Listener(private val number: Int) : WebSocketListener() {
        override fun onMessage(webSocket: WebSocket, text: String) {
            when (val message = Protocol.read(text)) {
                is Protocol.Message.Challenge -> {
                    val key = identity.publicKey()
                    val signature = key?.let { identity.sign(Protocol.signed(server.origin, message.nonce)) }
                    if (key == null || signature == null) {
                        // Only a key the Keystore says it does not have ends
                        // it. A Keystore that would not answer or sign this
                        // once is tried again.
                        val gone = identity.held() == Identity.Held.NO
                        webSocket.close(1000, null)
                        main.post { ended(number, if (gone) Protocol.REFUSED else null) }
                    } else {
                        webSocket.send(Protocol.auth(key, server.origin, signature, BuildConfig.VERSION_NAME))
                    }
                }
                is Protocol.Message.Ready -> main.post {
                    if (number == generation) {
                        // The device is what the server says the key is for.
                        identity.device = message.device
                        backoff.reset()
                        Connection.set(Connection.State.CONNECTED)
                        // A new connection knows nothing of what the last was told.
                        told = null
                        toldLock = null
                        tellAdb(always = true)
                        tellWhere()
                        tellLock()
                    }
                }
                is Protocol.Message.Ask -> main.post {
                    if (number == generation) {
                        when (message.what) {
                            "adb" -> tellAdb(always = true)
                            "location" -> message.id?.let { locator.ask(it, Asker(number)) }
                            "weather" -> message.id?.let { nearby.ask(it, Asker(number)) }
                        }
                    }
                }
                // Only the websocket in use is listened to: one that has
                // been given up may still be handed a message, and what it
                // says could be out of date. The server sends a
                // notification again until it is acknowledged, so the
                // answer follows the showing, and says when Android did
                // not let the app show it.
                is Protocol.Message.Notify -> main.post {
                    if (number == generation) {
                        val shown = notices.show(message) != Notices.Shown.NOT_ALLOWED
                        webSocket.send(Protocol.ack(message.id, shown))
                    }
                }
                is Protocol.Message.Dismiss -> main.post {
                    if (number == generation) {
                        notices.dismiss(message)
                        webSocket.send(Protocol.ack(message.id))
                    }
                }
                Protocol.Message.Other -> Unit
            }
        }

        // The server's reason is acted on as soon as it is heard, since
        // the close may never finish.
        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            webSocket.close(1000, null)
            main.post { ended(number, code, reason) }
        }

        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) {
            main.post { ended(number, code, reason) }
        }

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) {
            // The reason names no secret: there is none on this connection.
            Log.i(TAG, "The connection to the server failed: ${t.javaClass.simpleName}")
            main.post { ended(number, null) }
        }
    }

    // Tells the server whether the user has let Joseph ask where the phone
    // is, so that it need not ask a phone that would answer "off". Turned
    // off, a fix that is being found is given up first.
    private fun tellWhere() {
        if (!where.allowed) {
            locator.off()
            nearby.off()
        }
        if (Connection.state == Connection.State.CONNECTED) socket?.send(Protocol.state(where.allowed))
    }

    // Tells the server how the screen lock stands, when that differs from
    // what it was told on this connection: whether the phone has a lock
    // that asks for something, and the public half of the unlock key,
    // which is made here the first time.
    private fun tellLock() {
        if (Connection.state != Connection.State.CONNECTED || keys.isShutdown) return
        keys.execute {
            val secure = getSystemService(KeyguardManager::class.java).isDeviceSecure
            val lock = Protocol.lock(unlockKey.publicKey(), secure)
            main.post {
                if (Connection.state == Connection.State.CONNECTED && lock != toldLock) {
                    toldLock = lock
                    socket?.send(lock)
                }
            }
        }
    }

    // The websocket a request for where the phone is came on, which is
    // the one its answer goes to: an answer for a websocket that has been
    // given up is dropped.
    private inner class Asker(private val number: Int) : Locator.Asker {
        override fun live(): Boolean = number == generation && Connection.state == Connection.State.CONNECTED

        override fun send(text: String) {
            if (live()) socket?.send(text)
        }
    }

    // Looks for adb and tells the server where it is: [always], or only
    // when that differs from what the server was told last. The look is
    // made away from the main thread, and what it finds goes to whichever
    // websocket is in use by then.
    //
    // One look is made at a time. Whoever asks while one is under way is
    // answered by it, so however often the server asks, the phone browses
    // its network once at a time and nothing queues up.
    private fun tellAdb(always: Boolean) {
        if (Connection.state != Connection.State.CONNECTED || looking.isShutdown) return
        tellWhatever = tellWhatever || always
        if (lookingNow) return
        lookingNow = true
        looking.execute {
            val found = adb.find()
            main.post {
                val whatever = tellWhatever
                lookingNow = false
                tellWhatever = false
                if (Connection.state == Connection.State.CONNECTED && (whatever || found != told)) {
                    told = found
                    socket?.send(Protocol.adb(found.address, found.port, found.kind))
                }
            }
        }
    }

    // The websocket numbered [number] has ended, with the server's close
    // code and reason if it gave them. A websocket can say so more than once, on
    // closing, closed and failure, and only the first is acted on.
    private fun ended(number: Int, code: Int?, reason: String? = null) {
        if (number != generation) return
        generation++
        socket = null
        when (val after = Protocol.after(code, reason)) {
            Protocol.After.LOGGED_OUT_ELSEWHERE, Protocol.After.FORGET -> {
                Log.i(TAG, "The server refused this app's key, so it is forgotten")
                identity.forget()
                unlockKey.forget()
                // What the server sent is the logged-out device's. The
                // app says itself that the connection is over, since a
                // login warning the server had for it went with the device.
                notices.clear()
                notices.ended(elsewhere = after == Protocol.After.LOGGED_OUT_ELSEWHERE)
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
        /**
         * Whether the assistant gesture has the app open over the lock
         * screen, which `MainActivity` says and [Nearby] asks. They run
         * in one process, on its main thread.
         */
        val leave = Nearby.Leave(SystemClock::elapsedRealtime)

        private const val TAG = "JosephConnection"
        private const val CHANNEL = "connection"
        private const val NOTIFICATION = 1

        /**
         * How often the app pings, to notice a dead connection. The server
         * pings more often, which is what keeps the connection open.
         */
        private const val PING_SECONDS = 90L

        /**
         * Starts the service if the app is enrolled, and says whether it
         * is started. Android refuses a start from the background in some
         * states, such as an app whose battery use is restricted. The
         * connection then waits for the app to be opened, which calls
         * this again.
         */
        fun start(context: Context): Boolean {
            if (!Identity(context).enrolled) return false
            return try {
                context.startForegroundService(Intent(context, ConnectionService::class.java))
                true
            } catch (_: IllegalStateException) {
                // ForegroundServiceStartNotAllowedException is one of these.
                Log.i(TAG, "Android did not let the connection start in the background")
                false
            } catch (_: SecurityException) {
                Log.i(TAG, "Android did not let the connection start")
                false
            }
        }

        /** Has the running service tell the server how the phone's switches stand now. */
        fun tellState(context: Context) {
            if (!Identity(context).enrolled || Connection.state == Connection.State.OFF) return
            try {
                context.startService(Intent(context, ConnectionService::class.java).setAction(ACTION_STATE))
            } catch (_: IllegalStateException) {
                // The app is in the background. The server hears on the next connection.
            }
        }

        private const val ACTION_STATE = "io.github.garth.joseph.STATE"

        fun stop(context: Context) {
            context.stopService(Intent(context, ConnectionService::class.java))
        }
    }
}
