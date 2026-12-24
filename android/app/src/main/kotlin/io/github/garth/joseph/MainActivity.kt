package io.github.garth.joseph

import android.Manifest
import android.annotation.SuppressLint
import android.app.AlertDialog
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.os.PowerManager
import android.provider.MediaStore
import android.provider.Settings
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.webkit.CookieManager
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.OnBackPressedCallback
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.ActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.FileProvider
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONException
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.time.LocalDateTime
import java.time.format.DateTimeFormatter
import java.util.Base64

/**
 * The whole app: Joseph's web app in a WebView, and what a browser tab
 * would not give it.
 *
 *   * Only the server's own pages open here, not a task's files. Other
 *     links go to the app that takes them (see [Links]).
 *   * The attach button offers the camera beside the phone's files, once
 *     the user has let the app use it.
 *   * Other apps can share files and text to Joseph (see [Share]).
 *   * Downloads are saved by the app itself (see [Downloads]).
 *   * The server's pages may use the microphone, for dictation. Android
 *     asks the user the first time.
 *   * The login page may use the camera, to scan the QR code that `joseph
 *     login` shows. Android asks for that the first time too.
 *   * A touch is not cancelled when another window takes the focus for a
 *     moment, so a hold on the microphone lasts until the finger lifts
 *     (see [TouchFocus]).
 *   * Back closes what is open over the page before it leaves the page
 *     (see [Back]).
 *   * Push-to-talk: the volume keys or a wired headset's button can be
 *     held to dictate, when the page's settings choose one, and the app
 *     tells the page each press and release (see [PushToTalk]).
 *   * The page runs edge to edge, under the system's bars (see [SafeArea]).
 *   * When the server cannot be reached, the app shows a screen of its own
 *     with a button to try again. A page of the server's that says the
 *     editor is restarting is shown as it is (see [Server.editorAnswer]).
 *   * The settings page can set up the app's own connection to the
 *     server, which [ConnectionService] then keeps open while the app is
 *     closed (see [Identity]). The server's notifications arrive over
 *     it, and a press on one opens the page it is about (see [Notices]).
 *
 * Whom the app trusts is in the network security configuration, which the
 * build writes from the server's address and its CA (app/build.gradle.kts).
 */
class MainActivity : ComponentActivity() {
    private val server = Server(BuildConfig.SERVER_URL)

    private lateinit var web: PageView
    private lateinit var unreachable: View
    private lateinit var unreachableDetail: TextView

    /** Set while a page is loading and has failed, so that it is not shown as loaded. */
    private var failed = false

    /** The address of the page last asked for, which is what "Try again" loads. */
    private var wanted: String? = null

    /** The page's request for files, until the chooser comes back. */
    private var chooser: ValueCallback<Array<Uri>>? = null

    /** The file the camera was given to write into. */
    private var photo: File? = null

    /** What another app shared, until a page takes it. Read from the WebView's own threads too. */
    @Volatile
    private var share: Share? = null

    /** The way to speak to the page now showing, once it has said hello. */
    private var page: JavaScriptReplyProxy? = null

    private val choosing = registerForActivityResult(ActivityResultContracts.StartActivityForResult(), ::chosen)

    /** A page's request for the microphone, while Android asks the user. */
    private var listening: PermissionRequest? = null

    private val askingForMicrophone = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val request = listening ?: return@registerForActivityResult
        listening = null
        if (granted) request.grant(arrayOf(PermissionRequest.RESOURCE_AUDIO_CAPTURE)) else request.deny()
    }

    /** The login page's request for the camera, while Android asks the user. */
    private var scanning: PermissionRequest? = null

    private val askingForCamera = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val request = scanning ?: return@registerForActivityResult
        scanning = null
        if (granted) request.grant(arrayOf(PermissionRequest.RESOURCE_VIDEO_CAPTURE)) else request.deny()
    }

    /** The file chooser, while Android asks whether it may offer the camera. */
    private var choice: Intent? = null

    private val askingForPhotos = registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
        val pick = choice ?: return@registerForActivityResult
        choice = null
        choose(pick, photos = granted)
    }

    /**
     * Whether the page said something Back closes is open over it: a viewer,
     * an overlay, the menu or the topic list. See Back.
     */
    private var viewersOpen = false

    /** The key the page chose for push-to-talk, and what is held. */
    private val pushToTalk = PushToTalk()

    /** The app's key and the device it is enrolled for. */
    private lateinit var identity: Identity

    // Android has answered about notifications. The connection is set up
    // either way: without them its own notification is only not shown.
    private val askingForNotifications = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        makeKey()
    }

    // The settings turned notifications on, and Android has said whether
    // the app may show them. The page is told either way.
    private val askingToNotify = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        tellConnection()
    }

    /** Whether the user has let Joseph ask where the phone is, and what Android allows. */
    private lateinit var where: Where

    // Android has answered about the location while the app is open. If
    // it allowed it, Android is asked next to allow it all the time, since
    // the connection answers while the app is closed. Android puts that
    // question on a page of its own settings.
    private val askingForLocation = registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { granted ->
        if (granted.values.any { it }) {
            askingForLocationAlways.launch(Manifest.permission.ACCESS_BACKGROUND_LOCATION)
        } else {
            locationAnswered()
        }
    }

    private val askingForLocationAlways = registerForActivityResult(ActivityResultContracts.RequestPermission()) {
        locationAnswered()
    }

    /** Set from a request to connect until its key has been made, so that a second request waits. */
    private var connecting = false

    /** The public key the app last gave a page to enrol, in Base64, until the server has taken it. */
    private var offered: String? = null

    private val connectionChanged: () -> Unit = { runOnUiThread { tellConnection() } }

    private val back = object : OnBackPressedCallback(false) {
        override fun handleOnBackPressed() = goBack()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // The page is drawn under the status bar and the navigation bar,
        // which are both clear. Their icons are dark in the light theme and
        // light in the dark, as the page is, and stay readable on the
        // picture behind the page.
        enableEdgeToEdge()
        // With three-button navigation Android would lay a pale or dark
        // band behind the buttons. The page keeps its own controls clear of
        // the buttons, so the band is not needed.
        window.isNavigationBarContrastEnforced = false
        super.onCreate(savedInstanceState)

        web = PageView(this, ::released)
        unreachable = unreachableView()
        val root = FrameLayout(this).apply {
            addView(web, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
            addView(unreachable, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
        }
        setContentView(root)

        // The WebView fills the screen, and the page keeps its header and
        // message box clear of the system's bars and the camera's cutout
        // itself: the WebView passes the insets it is given on to the page
        // as env(safe-area-inset-*), which the page reads with
        // viewport-fit=cover (root.html.heex). The keyboard is the
        // exception. The WebView is made shorter by the keyboard's height,
        // so the page is laid out above it as in a browser and the
        // keyboard handling in assets/js/viewport.js sees what it expects.
        // The insets passed on are cut by as much, so that the navigation
        // bar the keyboard covers is not kept clear as well.
        //
        // A WebView too old to pass the insets on would put the header
        // under the status bar, so with one of those the page is kept
        // clear of the bars, which then show the window's colour.
        val underBars = SafeArea.reported(WebViewCompat.getCurrentWebViewPackage(this)?.versionName)
        ViewCompat.setOnApplyWindowInsetsListener(root) { view, insets ->
            val keyboard = insets.getInsets(WindowInsetsCompat.Type.ime()).bottom
            if (underBars) {
                view.setPadding(0, 0, 0, keyboard)
                insets.inset(0, 0, 0, keyboard)
            } else {
                val edges = insets.getInsets(
                    WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()
                )
                view.setPadding(edges.left, edges.top, edges.right, maxOf(edges.bottom, keyboard))
                insets.inset(edges.left, edges.top, edges.right, maxOf(edges.bottom, keyboard))
            }
        }

        configure(web)
        onBackPressedDispatcher.addCallback(this, back)
        clearOldPhotos()

        // The connection runs whether or not the app is open. Opening the
        // app starts it again if something stopped it.
        identity = Identity(this)
        where = Where(this, Notices(this).apply { prepare() })
        Connection.listen(connectionChanged)
        ConnectionService.start(this)

        // An activity that is started again is handed the intent it first
        // had, and a share in it has been dealt with already.
        if (savedInstanceState == null) receive(intent)
        val pressed = if (savedInstanceState == null) notificationPage(intent) else null
        if (pressed != null) {
            web.loadUrl(pressed)
        } else if (savedInstanceState == null || web.restoreState(savedInstanceState) == null) {
            web.loadUrl(server.start)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receive(intent)
        notificationPage(intent)?.let { web.loadUrl(it) }
    }

    // The page a pressed notification is about, when the intent is such a
    // press. Any app can start this activity, so the page is one of the
    // few a notification can name (Server.notificationPage), and an
    // intent that names another opens the conversation.
    private fun notificationPage(intent: Intent?): String? {
        if (intent?.action != Notices.ACTION_OPEN) return null
        return server.notificationPage(intent.getStringExtra(Notices.EXTRA_PAGE)) ?: server.start
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        web.saveState(outState)
    }

    // Android may have refused to start the connection while the app was
    // in the background. Coming back to the app starts it.
    override fun onStart() {
        super.onStart()
        ConnectionService.start(this)
    }

    override fun onPause() {
        super.onPause()
        // No release comes for a button held while the app goes.
        pushToTalk.releaseAll().forEach { tellPushToTalk(it, false) }
        // The login is a cookie, and it is written out before the app can be stopped.
        CookieManager.getInstance().flush()
    }

    // The notification shade, or a dialog, can take the focus without the
    // app pausing, and the push-to-talk key's release then goes to it.
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (!hasFocus && pushToTalk.lostFocus()) tellPushToTalk(PushToTalk.KEY_SOURCE, false)
    }

    override fun onDestroy() {
        // A page waiting on Android's own dialog is answered, or its
        // getUserMedia would never settle after a rotation.
        listening?.deny()
        listening = null
        scanning?.deny()
        scanning = null
        choice = null
        chooser?.onReceiveValue(null)
        chooser = null
        Connection.unlisten(connectionChanged)
        web.destroy()
        super.onDestroy()
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun configure(web: WebView) {
        web.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            // Nothing on the page may read the phone's files by address.
            allowFileAccess = false
            allowContentAccess = false
            setSupportMultipleWindows(false)
            userAgentString = Server.userAgent(userAgentString, BuildConfig.VERSION_NAME)
            // A dictation that push-to-talk starts from a button the app
            // hears (PushToTalk) begins with no touch on the page, and the
            // page's audio would otherwise wait for one.
            mediaPlaybackRequiresUserGesture = false
        }
        CookieManager.getInstance().setAcceptCookie(true)
        CookieManager.getInstance().setAcceptThirdPartyCookies(web, false)

        web.webViewClient = Pages()
        web.webChromeClient = Chrome()
        web.setDownloadListener(Downloads(this, server, web.settings.userAgentString))

        // The page and the app speak through window.JosephAndroid, which
        // exists only on the server's own pages, never on a page from
        // elsewhere or one the server sandboxes (a task's files).
        if (WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            WebViewCompat.addWebMessageListener(web, "JosephAndroid", setOf(server.origin)) { _, message, _, main, reply ->
                if (main) heard(message.data, reply)
            }
        }
    }

    // What the page says: "hello" when it has loaded and again when a
    // message box is ready, "taken" when it has a share's contents,
    // "watch-release" when it has lost a touch that is still going on (a
    // hold on the microphone) and wants to hear when it ends, "viewers"
    // when something Back closes (a viewer, an overlay, the menu) opens
    // over it or the last one closes, "back-unhandled" when it was asked
    // to close one and none was open by then, and for the app's own
    // connection "connection-state", "connect", "enrolled", "disconnect",
    // "notifications-ask", "location-on" and "location-off"
    // (assets/js/phone.js has what each means), and "ptt-key" with the key
    // the app is to catch for push-to-talk, or null for none
    // (assets/js/ptt.js).
    // They are meant to come from the settings, but any page of the server's
    // origin can send them, the editor's among them, so none of them is
    // acted on alone where it would cost the user their connection.
    private fun heard(data: String?, reply: JavaScriptReplyProxy) {
        val message = try {
            JSONObject(data ?: return)
        } catch (_: JSONException) {
            return
        }
        when (message.optString("type")) {
            "hello" -> {
                page = reply
                offer()
            }
            "taken" -> if (message.optString("id") == share?.id) share = null
            "watch-release" -> {
                page = reply
                web.watchRelease()
            }
            "viewers" -> {
                page = reply
                viewersOpen = message.optBoolean("open")
                updateBack()
            }
            "back-unhandled" -> when (Back.afterUnhandled(web.canGoBack())) {
                Back.Step.PREVIOUS_PAGE -> web.goBack()
                else -> leave()
            }
            "connection-state" -> {
                page = reply
                tellConnection()
            }
            "connect" -> {
                page = reply
                connect()
            }
            "enrolled" -> enrolled(message.optString("public_key"))
            "disconnect" -> disconnect()
            "location-on" -> {
                page = reply
                allowLocation()
            }
            "location-off" -> {
                page = reply
                where.allowed = false
                ConnectionService.tellState(this)
                tellConnection()
            }
            "ptt-key" -> {
                page = reply
                val name = if (message.isNull("key")) null else message.optString("key")
                if (pushToTalk.choose(name)) tellPushToTalk(PushToTalk.KEY_SOURCE, false)
            }
            "notifications-ask" -> {
                page = reply
                if (notificationsAllowed()) tellConnection() else askingToNotify.launch(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
    }

    // What the settings page shows of the connection: whether the app
    // holds an enrolled key, the device the server said it is for, how
    // the connection stands, and whether Android lets the app show
    // notifications.
    private fun tellConnection() {
        val enrolled = identity.enrolled
        val message = JSONObject()
            .put("type", "connection")
            .put("enrolled", enrolled)
            .put("device", (if (enrolled) identity.device else null) ?: JSONObject.NULL)
            .put("state", Connection.state.word)
            .put("notifications", notificationsAllowed())
            .put("location", where.state())
        page?.postMessage(message.toString())
    }

    private fun notificationsAllowed(): Boolean = Notices(this).allowed()

    // A page asked for the phone to be connected. Any page of the server
    // can ask, not only the settings page with the user's finger on the
    // button, so where a connection would be lost by it the app asks the
    // user itself. One request is dealt with at a time.
    private fun connect() {
        if (connecting) return
        if (identity.enrolled) {
            ask(R.string.connection_replace, R.string.connection_replace_yes) { allowThenMakeKey() }
        } else {
            allowThenMakeKey()
        }
    }

    // Android is asked first to let the app show notifications, the
    // service's own among them, and then the key is made.
    private fun allowThenMakeKey() {
        if (connecting) return
        connecting = true
        if (notificationsAllowed()) makeKey() else askingForNotifications.launch(Manifest.permission.POST_NOTIFICATIONS)
    }

    // A new key pair, whose public half goes to the page, which is logged
    // in and so can enrol it with the server. Any earlier key is gone
    // first, and with it the connection that used it. The Keystore can
    // take a moment, so it is asked away from the main thread.
    private fun makeKey() {
        ConnectionService.stop(this)
        offered = null
        Thread {
            val key = try {
                Base64.getEncoder().encodeToString(identity.create())
            } catch (_: Exception) {
                null
            }
            runOnUiThread {
                connecting = false
                offered = key
                val message = if (key != null) {
                    JSONObject().put("type", "app-key").put("public_key", key).put("app", BuildConfig.VERSION_NAME)
                } else {
                    JSONObject().put("type", "connection-failed")
                }
                page?.postMessage(message.toString())
            }
        }.start()
    }

    // The server has taken a key. The app starts with it only if it is
    // the key the app offered last and still holds, so that a page cannot
    // start it with another, and an answer about an earlier key is
    // dropped. It then asks, once, not to be put to sleep with the apps
    // Android saves battery on, so that the connection lasts while the
    // phone is idle.
    private fun enrolled(key: String) {
        val held = identity.publicKey()?.let { Base64.getEncoder().encodeToString(it) }
        if (key.isEmpty() || key != offered || key != held) return
        offered = null
        identity.enrol()
        ConnectionService.start(this)
        tellConnection()
        askToStayAwake()
    }

    @SuppressLint("BatteryLife")
    private fun askToStayAwake() {
        val preferences = getPreferences(MODE_PRIVATE)
        if (preferences.getBoolean(ASKED_TO_STAY_AWAKE, false)) return
        if (getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(packageName)) return
        preferences.edit().putBoolean(ASKED_TO_STAY_AWAKE, true).apply()
        try {
            startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
            )
        } catch (_: ActivityNotFoundException) {
            // This phone has no such question. The connection still runs.
        }
    }

    // A page asked for the phone to be disconnected. The app asks the
    // user itself, since any page of the server can send this, and only
    // then stops the service and removes the key. The page is told, so
    // that the server forgets its half too.
    private fun disconnect() {
        if (!identity.enrolled) {
            tellConnection()
            return
        }
        ask(R.string.connection_stop, R.string.connection_stop_yes) {
            ConnectionService.stop(this)
            identity.forget()
            // What the server sent was for the connection that is going.
            Notices(this).clear()
            tellConnection()
            page?.postMessage(JSONObject().put("type", "disconnected").toString())
        }
    }

    // A page asked that Joseph may ask where this phone is. Any page of the
    // server can send this, so the app asks the user itself, and only a
    // yes there turns the switch on. Android's own questions follow.
    private fun allowLocation() {
        ask(R.string.location_allow, R.string.location_allow_yes) {
            where.allowed = true
            askingForLocation.launch(
                arrayOf(Manifest.permission.ACCESS_FINE_LOCATION, Manifest.permission.ACCESS_COARSE_LOCATION)
            )
        }
    }

    // Android has said what it allows. The page and the server are told
    // how it stands now. The phone gives its location only when it can
    // show that it was read, so Android is asked for notifications too if
    // it does not allow them yet.
    private fun locationAnswered() {
        ConnectionService.tellState(this)
        if (where.allowed && !notificationsAllowed()) {
            askingToNotify.launch(Manifest.permission.POST_NOTIFICATIONS)
        } else {
            tellConnection()
        }
    }

    // A question of the app's own, which no page can answer for the user.
    private fun ask(question: Int, yes: Int, then: () -> Unit) {
        AlertDialog.Builder(this)
            .setMessage(question)
            .setPositiveButton(yes) { _, _ -> then() }
            .setNegativeButton(android.R.string.cancel, null)
            .show()
    }

    // Back closes what is open over the page first: the page closes the
    // topmost and says again if another is still open. See Back.
    private fun goBack() {
        val open = viewersOpen && page != null
        when (Back.step(open, web.canGoBack())) {
            Back.Step.CLOSE_LAYER -> {
                viewersOpen = false
                updateBack()
                page?.postMessage(JSONObject().put("type", "back").toString())
            }
            Back.Step.PREVIOUS_PAGE -> web.goBack()
            Back.Step.LEAVE -> leave()
        }
    }

    // What Android does with Back when the app does not take it.
    private fun leave() {
        back.isEnabled = false
        onBackPressedDispatcher.onBackPressed()
        updateBack()
    }

    private fun updateBack() {
        back.isEnabled = Back.taken(viewersOpen && page != null, web.canGoBack())
    }

    // The touch the page watched has ended.
    private fun released() {
        page?.postMessage(JSONObject().put("type", "released").toString())
    }

    // The key the page chose for push-to-talk goes to the page as a press
    // and a release, and goes no further: it does not change the volume.
    // Every other key is Android's and the page's as usual.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val down = event.action == KeyEvent.ACTION_DOWN
        if (!down && event.action != KeyEvent.ACTION_UP) return super.dispatchKeyEvent(event)
        return when (pushToTalk.key(event.keyCode, down, event.repeatCount)) {
            PushToTalk.Key.PASS -> super.dispatchKeyEvent(event)
            PushToTalk.Key.EAT -> true
            PushToTalk.Key.DOWN -> {
                tellPushToTalk(PushToTalk.KEY_SOURCE, true)
                true
            }
            PushToTalk.Key.UP -> {
                tellPushToTalk(PushToTalk.KEY_SOURCE, false)
                true
            }
        }
    }

    // A push-to-talk button went down or up. A Flic button will say the
    // same, with "flic" as its source.
    private fun tellPushToTalk(source: String, down: Boolean) {
        page?.postMessage(JSONObject(pushToTalk.message(source, down)).toString())
    }

    // A share from another app waits until a page takes it. The page may
    // not have loaded yet, or may be the login page.
    private fun receive(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) return
        val received = Share.from(intent, contentResolver, packageName)
        if (received == null) {
            toast(getString(R.string.share_nothing))
            return
        }
        share = received
        offer()
    }

    private fun offer() {
        val waiting = share ?: return
        page?.postMessage(waiting.message(server))
    }

    // The bytes of a shared file, for the page that was told its address.
    private fun shared(request: WebResourceRequest): WebResourceResponse? {
        if (request.url.host != server.host) return null
        val (id, index) = server.shareRequest(request.url.path) ?: return null
        val file = share?.takeIf { it.id == id }?.files?.getOrNull(index)
            ?: return WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), "".byteInputStream())
        return try {
            val bytes = contentResolver.openInputStream(file.uri) ?: throw IOException("no stream")
            WebResourceResponse(file.type, null, 200, "OK", mapOf("Cache-Control" to "no-store"), bytes)
        } catch (_: IOException) {
            unreadable(file)
        } catch (_: SecurityException) {
            unreadable(file)
        }
    }

    private fun unreadable(file: SharedFile): WebResourceResponse {
        runOnUiThread { toast(getString(R.string.share_unreadable, file.name)) }
        return WebResourceResponse("text/plain", "utf-8", 404, "Not Found", emptyMap(), "".byteInputStream())
    }

    private inner class Pages : WebViewClient() {
        // Links the page follows. The WebView offers no http or https
        // navigation of a subframe here (only the main frame's can be
        // overridden), and none made with POST, so this is one of three
        // checks: shouldInterceptRequest and onPageStarted catch the rest.
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            if (!request.isForMainFrame) return false
            val destination = server.destination(request.url.toString())
            if (destination == Destination.APP) return false
            Links.open(this@MainActivity, request.url, destination)
            return true
        }

        // A main-frame request for anything but the app's own pages that
        // got past shouldOverrideUrlLoading, such as a form posted to
        // another site, is answered here with nothing, so it never leaves
        // the phone. Nothing is handed to the browser: a POST cannot be.
        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            if (request.isForMainFrame && server.destination(request.url.toString()) != Destination.APP) {
                return WebResourceResponse("text/plain", "utf-8", 204, "No Content", emptyMap(), "".byteInputStream())
            }
            return shared(request)
        }

        override fun onPageStarted(view: WebView, url: String?, favicon: android.graphics.Bitmap?) {
            // The last check: a page that is not the app's never stays in
            // it, however it got there (a redirect of a POST, or history
            // restored from an older build). Joseph's last page comes back.
            if (url != null && url != "about:blank" && server.destination(url) != Destination.APP) {
                view.stopLoading()
                view.loadUrl(wanted ?: server.start)
                return
            }
            failed = false
            if (url != null && url != "about:blank") wanted = url
            // The page that said hello is going away, with any viewer, and
            // the new one says which key it wants caught.
            page = null
            pushToTalk.reset()
            viewersOpen = false
            updateBack()
        }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (request.isForMainFrame) fail()
        }

        // The proxy in front of the server answers for it when it is down.
        // The server gives these itself for the editor, with a page that
        // says the editor is restarting or not answering, and that page
        // is shown.
        override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
            val down = response.statusCode >= 502 && response.statusCode <= 504
            if (request.isForMainFrame && down && !server.editorAnswer(response.responseHeaders)) fail()
        }

        override fun onPageFinished(view: WebView, url: String?) {
            if (!failed) unreachable.visibility = View.GONE
        }

        override fun doUpdateVisitedHistory(view: WebView, url: String?, reload: Boolean) {
            updateBack()
        }

        // The system may stop the WebView's own process to free memory.
        // The activity starts again with the page it was on.
        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            recreate()
            return true
        }
    }

    private fun fail() {
        failed = true
        unreachableDetail.text = getString(R.string.unreachable_detail, server.origin)
        unreachable.visibility = View.VISIBLE
    }

    private inner class Chrome : WebChromeClient() {
        // getUserMedia in the page. Only the microphone or the camera, and
        // only for the server's own pages; Android's own permission is asked
        // for first if the app does not have it yet.
        override fun onPermissionRequest(request: PermissionRequest) {
            val allowed = server.capture(request.origin?.toString(), request.resources)
            if (allowed.isEmpty()) {
                request.deny()
                return
            }
            if (Server.VIDEO_CAPTURE in allowed) {
                if (mayUseCamera()) {
                    request.grant(allowed)
                    return
                }
                scanning?.deny()
                scanning = request
                askingForCamera.launch(Manifest.permission.CAMERA)
                return
            }
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                request.grant(allowed)
                return
            }
            listening?.deny()
            listening = request
            askingForMicrophone.launch(Manifest.permission.RECORD_AUDIO)
        }

        override fun onPermissionRequestCanceled(request: PermissionRequest) {
            if (listening == request) listening = null
            if (scanning == request) scanning = null
        }

        override fun onShowFileChooser(
            view: WebView,
            callback: ValueCallback<Array<Uri>>,
            params: FileChooserParams,
        ): Boolean {
            chooser?.onReceiveValue(null)
            chooser = callback

            val types = params.acceptTypes.orEmpty().filter { it.isNotBlank() }
            val mimes = types.filter { "/" in it }
            val files = Intent(Intent.ACTION_GET_CONTENT).apply {
                addCategory(Intent.CATEGORY_OPENABLE)
                type = mimes.singleOrNull() ?: "*/*"
                if (mimes.size > 1) putExtra(Intent.EXTRA_MIME_TYPES, mimes.toTypedArray())
                putExtra(Intent.EXTRA_ALLOW_MULTIPLE, params.mode == FileChooserParams.MODE_OPEN_MULTIPLE)
            }
            val pick = Intent.createChooser(files, getString(R.string.chooser_title))
            if (!takesPhotos(types) || !hasCameraApp()) return choose(pick, photos = false)
            if (mayUseCamera()) return choose(pick, photos = true)
            choice = pick
            askingForPhotos.launch(Manifest.permission.CAMERA)
            return true
        }
    }

    private fun mayUseCamera(): Boolean =
        checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED

    // Opens the chooser, with the camera in it when `photos`. Android lets an
    // app that declares the CAMERA permission, as this one does for the QR
    // scanner, open the camera app only once the user has granted it. So
    // without it the chooser has the phone's files alone.
    private fun choose(pick: Intent, photos: Boolean): Boolean {
        if (photos) pick.putExtra(Intent.EXTRA_INITIAL_INTENTS, arrayOf(camera()))
        return try {
            choosing.launch(pick)
            true
        } catch (_: ActivityNotFoundException) {
            // Null says that nothing was chosen, which leaves the page able
            // to ask again.
            chooser?.onReceiveValue(null)
            chooser = null
            true
        }
    }

    private fun hasCameraApp(): Boolean =
        Intent(MediaStore.ACTION_IMAGE_CAPTURE).resolveActivity(packageManager) != null

    // Whether a file input that lists these types would take a photo.
    private fun takesPhotos(types: List<String>): Boolean =
        types.isEmpty() || types.any { it in setOf("image/*", "image/jpeg", ".jpg", ".jpeg", "*/*") }

    // The camera app, asked to write one photo into a file of the app's own.
    private fun camera(): Intent {
        val folder = File(cacheDir, CAPTURES).apply { mkdirs() }
        val stamp = LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH.mm.ss"))
        val file = File(folder, "Photo $stamp.jpg")
        val address = FileProvider.getUriForFile(this, "$packageName.files", file)
        photo = file

        return Intent(MediaStore.ACTION_IMAGE_CAPTURE).apply {
            putExtra(MediaStore.EXTRA_OUTPUT, address)
            clipData = ClipData.newRawUri(null, address)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
    }

    private fun chosen(result: ActivityResult) {
        val callback = chooser ?: return
        chooser = null
        val taken = photo
        photo = null

        val picked = mutableListOf<Uri>()
        if (result.resultCode == RESULT_OK) {
            // A photo, when the camera wrote one. It names no file in its answer.
            if (taken != null && taken.length() > 0) {
                picked += FileProvider.getUriForFile(this, "$packageName.files", taken)
            } else {
                val clip = result.data?.clipData
                if (clip != null) {
                    for (index in 0 until clip.itemCount) clip.getItemAt(index).uri?.let { picked += it }
                }
                if (picked.isEmpty()) result.data?.data?.let { picked += it }
            }
        }
        callback.onReceiveValue(if (picked.isEmpty()) null else picked.toTypedArray())
    }

    // Photos are only needed until they are uploaded.
    private fun clearOldPhotos() {
        val limit = System.currentTimeMillis() - 24 * 60 * 60 * 1000
        File(cacheDir, CAPTURES).listFiles()?.filter { it.lastModified() < limit }?.forEach { it.delete() }
    }

    private fun unreachableView(): View {
        val padding = (24 * resources.displayMetrics.density).toInt()
        unreachableDetail = TextView(this).apply {
            gravity = Gravity.CENTER
            setPadding(0, padding / 2, 0, padding)
        }
        val title = TextView(this).apply {
            text = getString(R.string.unreachable_title)
            textSize = 20f
            gravity = Gravity.CENTER
        }
        val retry = Button(this).apply {
            text = getString(R.string.unreachable_retry)
            setOnClickListener { web.loadUrl(wanted ?: server.start) }
        }
        return LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            setPadding(padding, padding, padding, padding)
            // It fills the screen behind the system's bars, as the page
            // does, and keeps its words and button clear of them.
            ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
                val edges = insets.getInsets(
                    WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()
                )
                view.setPadding(
                    padding + edges.left,
                    padding + edges.top,
                    padding + edges.right,
                    padding + edges.bottom,
                )
                insets
            }
            setBackgroundColor(getColor(R.color.surface))
            // Presses do not fall through to the page behind.
            isClickable = true
            visibility = View.GONE
            addView(title, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            addView(unreachableDetail, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            addView(retry, LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT))
        }
    }

    private fun toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_LONG).show()

    private companion object {
        const val CAPTURES = "captures"

        /** In the activity's own preferences: the battery question has been put once. */
        const val ASKED_TO_STAY_AWAKE = "asked-to-stay-awake"
    }
}
