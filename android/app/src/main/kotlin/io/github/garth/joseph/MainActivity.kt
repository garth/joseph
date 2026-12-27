package io.github.garth.joseph

import android.Manifest
import android.annotation.SuppressLint
import android.app.AlertDialog
import android.app.KeyguardManager
import android.app.role.RoleManager
import android.content.BroadcastReceiver
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.content.res.Configuration
import android.graphics.Typeface
import android.net.Uri
import android.os.Bundle
import android.os.PowerManager
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.VibratorManager
import android.provider.MediaStore
import android.provider.Settings
import android.util.Log
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewGroup.LayoutParams.MATCH_PARENT
import android.view.ViewGroup.LayoutParams.WRAP_CONTENT
import android.view.WindowInsets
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
import androidx.core.view.WindowCompat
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
 *   * Joseph can be the phone's digital assistant: holding the power
 *     button opens the conversation with a dictation running, over the
 *     lock screen too, where a screen of the app's own covers the
 *     conversation (see [Assist]).
 *   * Joseph's replies can be read aloud with the phone's own
 *     text-to-speech, when the page's settings ask for it (see [Speech]).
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
    private lateinit var unreachable: ViewGroup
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

    /** The assistant gesture, until the page takes it, and the cover's words. */
    private val assist = Assist()

    /** Whether the app was opened over the lock screen by the gesture, and covers the page. */
    private var overLock = false

    /** Whether the page had the focus when the cover came, and is given it back. */
    private var pageFocused = false

    private lateinit var cover: View
    private lateinit var coverTitle: TextView
    private lateinit var coverWords: TextView
    private lateinit var coverButtons: LinearLayout

    /** What the cover shows now, and the page's text for it. */
    private var covering: Assist.Cover? = null
    private var coverDetail: String? = null

    /** The unlock Android has been asked for, if one is waited for. */
    private val unlocks = Unlocks()

    /** Removes the cover once the user unlocks the phone, however they do it. */
    private val present = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (Unlocks.unlocked(intent.action)) leaveLock()
        }
    }
    private var presentWatched = false

    /** Whether Android wanted the user to authenticate when the gesture came over the lock screen. */
    private var deviceLocked = false

    /** The key that shows the server the phone is unlocked. */
    private val unlockKey = UnlockKey()

    /** When read-aloud may read with the phone locked. */
    private val lockedReading = LockedReading(SystemClock::elapsedRealtime)

    /** Whether the reading's service is wanted (holdReading). */
    private var holding = false

    /** Looks again at whether the reading's service is needed, once the time for the next reply or for the gesture's is over. */
    private val holdAgain = Runnable { holdReading() }

    /** Keeps the page going while something is read, or waited for, out of sight. */
    private val pageAwake = PageAwake(SystemClock::uptimeMillis)
    private val stirPage = Runnable {
        // The page is told first, so that it does not take this for the
        // user coming back (assets/js/stir.js).
        tellPage(JSONObject().put("type", "stir"))
        web.postDelayed({
            if (isDestroyed) return@postDelayed
            web.stir()
            pageAwake.stirred()
            keepPageAwake()
        }, STIR_AFTER_MS)
    }

    /** Stops the reading, and the wait for the gesture's reply too: the notification's button, and the page when the user stops it there. */
    private val stopAllReading: () -> Unit = {
        lockedReading.replyUnwanted()
        stopReading()
        holdReading()
    }

    /** Whether a quick answer has been read aloud and may still be going on. */
    private var answerRead = false

    /** Stops what is read when the screen goes off, unless it is the reply to the gesture, and stops the countdown or the wait for an unlock. */
    private val screenOff = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (lockedReading.stopOnLock()) stopReading()
            unlockGivenUp()
            // With no page to say that nothing is going on, the cover goes by itself.
            if (assist.givenUp()) showCover(Assist.Cover.CLOSE, null)
            tellPage(JSONObject().put("type", "screen-off"))
        }
    }

    /** Looks again at the wait for the gesture's reply, which may have run out while the phone slept (lookAgain). */
    private val screenOn = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = lookAgain()
    }

    /** Stops what is read when headphones are taken out or lose their connection, and the wait for the gesture's reply. */
    private val headphonesOut = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) = stopAllReading()
    }

    /** Gives up on a page that has said nothing of the gesture's dictation, so the cover is never left without a way out. */
    private val unanswered = Runnable { if (overLock && assist.unanswered()) showCover(Assist.Cover.FAILED, getString(R.string.assist_no_answer)) }

    /** The phone's text-to-speech, started the first time the page asks for it. */
    private var speechStarted: Speech? = null
    private val speech: Speech
        get() = speechStarted ?: Speech(this) {
            page?.postMessage(it.toString())
            readingSaid(it)
        }.also { speechStarted = it }

    /**
     * Plays replies in the server's voice. What the server could not make
     * goes on in the phone's own, if the page sends it.
     */
    private val player: Player by lazy {
        Player(this, ::playerSays) { id, rest ->
            speech.speak(id, rest)
            holdReading()
        }
    }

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
        // The volume keys change the volume replies are read at, whether or
        // not one is being read.
        volumeControlStream = ReadingSound.STREAM
        ReadingService.open(this, stopAllReading)

        web = PageView(this, ::released)
        unreachable = unreachableView()
        cover = coverView()
        val root = FrameLayout(this).apply {
            addView(web, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
            addView(unreachable, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
            addView(cover, FrameLayout.LayoutParams(MATCH_PARENT, MATCH_PARENT))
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
        registerReceiver(screenOff, IntentFilter(Intent.ACTION_SCREEN_OFF), RECEIVER_NOT_EXPORTED)
        registerReceiver(screenOn, IntentFilter(Intent.ACTION_SCREEN_ON), RECEIVER_NOT_EXPORTED)
        registerReceiver(headphonesOut, IntentFilter(ReadingSound.ENDS), RECEIVER_NOT_EXPORTED)

        // Android started the activity again (the theme changed, say) and
        // may keep it over the lock screen as the one before was. This one
        // has no cover, so it leaves the lock screen.
        if (savedInstanceState != null) {
            setShowWhenLocked(false)
            setTurnScreenOn(false)
        }

        // The connection runs whether or not the app is open. Opening the
        // app starts it again if something stopped it.
        identity = Identity(this)
        where = Where(this, Notices(this).apply { prepare() })
        Connection.listen(connectionChanged)
        ConnectionService.start(this)

        // An activity that is started again is handed the intent it first
        // had, and a share in it has been dealt with already.
        if (savedInstanceState == null) {
            receive(intent)
            assistFrom(intent)
        }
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
        assistFrom(intent)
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
        pageAwake.shown()
        keepPageAwake()
        lookAgain()
    }

    // Once the app is out of sight it no longer opens over the lock screen
    // by itself: only the next gesture does that.
    override fun onStop() {
        super.onStop()
        pageAwake.hidden()
        keepPageAwake()
        if (unlockGivenUp()) tellPage(JSONObject().put("type", "unlock-failed"))
        if (!overLock) return
        // A stop that Android sends late can come after a new gesture. The
        // page then gives it up as it does when the screen goes off.
        if (Assist.listens(covering)) {
            assist.givenUp()
            tellPage(JSONObject().put("type", "screen-off"))
        }
        leaveLock()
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
        if (presentWatched) unregisterReceiver(present)
        unregisterReceiver(screenOff)
        unregisterReceiver(screenOn)
        unregisterReceiver(headphonesOut)
        web.removeCallbacks(unanswered)
        player.stop()
        speechStarted?.shutdown()
        web.removeCallbacks(holdAgain)
        web.removeCallbacks(stirPage)
        ReadingService.close(stopAllReading)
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
            // The page keeps the focus where it was when the app comes back
            // to it (from the cover, say), and not on its first control.
            setNeedInitialFocus(false)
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
    // (assets/js/ptt.js). For the assistant gesture "assist-taken",
    // "assist-state" and "unlock" (assets/js/assist.js), for the settings
    // "assistant-state" and "assistant-settings", and for reading aloud
    // "speak", "speak-stop" and "speech-info" (assets/js/read_aloud.js),
    // and "play-start", "play" and "play-end" (assets/js/server_voice.js).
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
                offerAssist()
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
            "assist-taken" -> assist.taken()
            "assist-state" -> {
                page = reply
                val state = message.optString("state")
                val text = Assist.textOf(message)
                if (state == "sent") {
                    lockedReading.assistSent(aloud = assist.sends() && message.optBoolean("aloud"))
                    holdReading()
                }
                if (assist.buzz(state)) buzz()
                // A quick answer is for the cover. If the phone was
                // unlocked while the server worked it out there is none,
                // and the page sends the words to Joseph as it would have,
                // unless the phone has locked again since.
                if (state == "answer" && !overLock) {
                    return tellPage(UnlockProof.open(getSystemService(KeyguardManager::class.java).isKeyguardLocked))
                }
                showCover(assist.cover(state, text), text)
                if (overLock && text != null && assist.reads(state, message.optBoolean("speak"), text, message.optBoolean("play"))) {
                    lockedReading.answer()
                    answerRead = true
                    player.stop()
                    speech.speak(Assist.ANSWER_ID, Speech.pieces(listOf(text)))
                    holdReading()
                }
                if (Assist.silent(state, message)) answerSilent(Assist.ANSWER_ID, R.string.assist_answer_no_voice)
            }
            "unlock" -> {
                page = reply
                unlock()
            }
            "unlock-proof" -> {
                page = reply
                proveUnlock(message)
            }
            "speak" -> {
                page = reply
                val id = Speech.safeId(message.optString("id")) ?: return
                val chunks = message.optJSONArray("chunks") ?: return
                // Nothing is read to a locked phone but the reply to the gesture.
                val locked = getSystemService(KeyguardManager::class.java).isKeyguardLocked
                if (!lockedReading.mayStart(locked)) return tellPage(Speech.state(id, "stopped"))
                player.stop()
                speech.speak(id, Speech.pieces(List(chunks.length()) { chunks.opt(it) }))
                holdReading()
            }
            "play-start" -> {
                page = reply
                val id = Speech.safeId(message.optString("id")) ?: return
                if (!mayPlay(id)) return tellPage(Speech.state(id, "stopped"))
                speechStarted?.stop()
                player.start(id)
                holdReading()
            }
            "play" -> player.play(message.optString("id"), message.optInt("index", -1), message.optString("audio"))
            "play-end" -> {
                val id = message.optString("id")
                val rest = message.optJSONArray("rest")
                val pieces = Speech.pieces(List(rest?.length() ?: 0) { rest?.opt(it) })
                if (player.end(id, pieces) && message.optBoolean("failed")) answerSilent(id)
            }
            // With "due" the user wants the reply that is still to come not read either.
            "speak-stop" -> if (message.optBoolean("due")) stopAllReading() else stopReading()
            "speech-info" -> {
                page = reply
                speech.info()
            }
            "assistant-state" -> {
                page = reply
                tellAssistant()
            }
            "assistant-settings" -> openAssistantSettings()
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
            unlockKey.forget()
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
        when (Back.step(open, web.canGoBack(), overLock)) {
            Back.Step.LEAVE_COVER -> moveTaskToBack(true)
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
        back.isEnabled = Back.taken(viewersOpen && page != null, web.canGoBack(), overLock)
    }

    // The touch the page watched has ended.
    private fun released() {
        page?.postMessage(JSONObject().put("type", "released").toString())
    }

    // The key the page chose for push-to-talk goes to the page as a press
    // and a release, and goes no further: it does not change the volume.
    // Every other key is Android's and the page's as usual.
    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        // Whether Android passes on the power button's release after the
        // assistant gesture: it has not on the phones tried, and the
        // dictation ends on a pause or a tap instead. Seen with
        // `adb logcat -s JosephAssist`.
        if (assist.waiting() || overLock) Log.i(ASSIST_LOG, "key ${KeyEvent.keyCodeToString(event.keyCode)} action ${event.action}")
        // Over the lock screen no key is a push-to-talk key either, so the
        // volume keys change the volume there.
        if (overLock) return !CoverKeys.passes(event.keyCode, event.metaState) || super.dispatchKeyEvent(event)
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

    override fun dispatchKeyShortcutEvent(event: KeyEvent): Boolean = overLock || super.dispatchKeyShortcutEvent(event)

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
            // What the page asked to be read goes with it.
            stopReading()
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
            // The dictation went with the page. Over the lock screen the
            // activity would come back uncovered, so it leaves first.
            if (overLock) {
                leaveLock()
                moveTaskToBack(true)
            }
            recreate()
            return true
        }
    }

    private fun fail() {
        failed = true
        unreachableDetail.text = getString(R.string.unreachable_detail, server.origin)
        unreachable.visibility = View.VISIBLE
        // The unreachable page is under the cover, and its button is for an unlocked phone.
        if (overLock) showCover(Assist.Cover.FAILED, getString(R.string.assist_unreachable))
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

    private fun unreachableView(): ViewGroup {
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

    // The assistant gesture. The page is told now if it has said hello, and
    // after its next hello otherwise. Over the lock screen the app shows
    // itself there, covered, and turns the screen on if it is off.
    private fun assistFrom(intent: Intent?) {
        if (intent == null || !Assist.asksForAssistant(intent.action)) return
        val launcher = Assist.launcherOf(launchedBy()?.toString())
        val roleHeld = getSystemService(RoleManager::class.java).isRoleHeld(RoleManager.ROLE_ASSISTANT)
        // Every ask is logged, the refused ones too, so that one that came
        // and was not taken can be seen with adb logcat -s JosephAssist.
        val trusted = Assist.gesture(intent.action, intent.flags) &&
            Assist.trusted(roleHeld, launcher, systemApp(launcher))
        Log.i(ASSIST_LOG, "assist ${intent.action} from $launcher, assistant $roleHeld: ${if (trusted) "taken" else "refused"}")
        if (!trusted) return
        stopAnswer()
        unlocks.over()
        assist.requested()
        val keyguard = getSystemService(KeyguardManager::class.java)
        if (keyguard.isKeyguardLocked) {
            overLock = true
            coverPage(true)
            // A push-to-talk key held now is not heard being let go.
            pushToTalk.releaseAll().forEach { tellPushToTalk(it, false) }
            ConnectionService.leave.given()
            deviceLocked = keyguard.isDeviceLocked
            setShowWhenLocked(true)
            setTurnScreenOn(true)
            if (!presentWatched) {
                registerReceiver(present, IntentFilter(Unlocks.PRESENT), Unlocks.PRESENT_FROM)
                presentWatched = true
            }
            updateBack()
            showCover(Assist.Cover.STARTING, null)
            web.removeCallbacks(unanswered)
            web.postDelayed(unanswered, Assist.WAIT_MS + 500)
        }
        offerAssist()
    }

    // The app that started the activity, as Android recorded it. The
    // intent's own referrer extras, which any sender can set, are put
    // aside while it is read. In onNewIntent it is the new intent's.
    private fun launchedBy(): Uri? {
        val given = intent
        setIntent(Intent())
        return try {
            referrer
        } finally {
            setIntent(given)
        }
    }

    // Whether a package is part of the system image. A package Android
    // will not show the app is not.
    private fun systemApp(name: String?): Boolean {
        if (name == null) return false
        return try {
            val flags = packageManager.getApplicationInfo(name, 0).flags
            flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
        } catch (_: PackageManager.NameNotFoundException) {
            false
        }
    }

    // The page is told whether the gesture came to a locked phone: only
    // then does it ask the server for a quick answer before an unlock. A
    // lock screen that a swipe dismisses is not a locked phone.
    private fun offerAssist() {
        if (!assist.waiting()) return
        val locked = UnlockProof.locked(overLock, deviceLocked)
        page?.postMessage(JSONObject().put("type", "assist").put("locked", locked).toString())
    }

    // A quick answer being read aloud stops when the user is done with it
    // or makes the gesture again.
    private fun stopAnswer() {
        assist.answerOver()
        if (!answerRead) return
        answerRead = false
        stopReading()
    }

    private fun stopReading() {
        player.stop()
        speechStarted?.stop()
    }

    // Whether the page may start a reading in the server's voice. The
    // rules are those for the phone's own: a quick answer once a gesture,
    // on the screen over the lock screen, and otherwise nothing to a locked
    // phone but the reply to the gesture.
    private fun mayPlay(id: String): Boolean {
        if (id == Assist.ANSWER_ID) {
            if (!overLock || !assist.plays()) return false
            lockedReading.answer()
            answerRead = true
            return true
        }
        return lockedReading.mayStart(getSystemService(KeyguardManager::class.java).isKeyguardLocked)
    }

    private fun playerSays(message: JSONObject) {
        tellPage(message)
        if (message.optString("state") == "error") answerSilent(message.optString("id"))
        readingSaid(message)
    }

    // Runs the service that lets a reading be heard out of sight for as
    // long as there is a reading or the gesture's reply is due (ReadingHold).
    private fun holdReading() {
        web.removeCallbacks(holdAgain)
        val due = lockedReading.dueFor()
        val what = ReadingHold.what(player.reading || speechStarted?.reading == true, due)
        if (what == ReadingHold.For.REPLY) web.postDelayed(holdAgain, due)
        ReadingService.want(stopAllReading, what)
        holding = what != null
        keepPageAwake()
    }

    private fun keepPageAwake() {
        web.removeCallbacks(stirPage)
        pageAwake.dueIn(holding)?.let { web.postDelayed(stirPage, it) }
    }

    // holdAgain runs on a clock that stops while the phone sleeps, so a wait
    // that is over by then ends once the phone is awake. It takes the
    // moment that a reading's end leaves for the next one, so as not to cut
    // that short.
    private fun lookAgain() {
        web.postDelayed(holdAgain, ReadingHold.NEXT_MS)
    }

    // A reading has begun or ended. One that came to its end keeps the
    // service for a moment, for the next reply the page has waiting; one
    // that was stopped or failed does not. Even then the look comes after
    // what is going on now, which may be the start of the reading that takes
    // its place.
    private fun readingSaid(message: JSONObject) {
        if (message.optString("type") != "speech") return
        val next = message.optString("state") == "done"
        web.removeCallbacks(holdAgain)
        web.postDelayed(holdAgain, if (next) ReadingHold.NEXT_MS else 0)
    }

    // The page and its notice are covered, so the cover itself says that
    // the answer it shows will not be heard.
    private fun answerSilent(id: String, why: Int = R.string.assist_answer_silent) {
        if (id != Assist.ANSWER_ID || covering != Assist.Cover.ANSWER) return
        assist.silenced(getString(why))
        showCover(Assist.Cover.ANSWER, coverDetail)
    }

    // The page has words to send, and asks for the phone to be unlocked
    // first. It is told "open" if it already was, "locked" once the user
    // has unlocked it, and "unlock-failed" if they did not. Only the unlock
    // asked for here counts, and only until it is given up (Unlocks). A lock screen
    // that goes without the user authenticating (a swipe, or a trusted
    // place or watch holding the phone open) counts as "open": Android
    // dismisses it at once, and that shows nothing of who holds the phone.
    // The page asks once more before it sends, if the server wants no proof.
    private fun unlock() {
        val keyguard = getSystemService(KeyguardManager::class.java)
        val awake = getSystemService(PowerManager::class.java).isInteractive
        if (UnlockProof.inUse(keyguard.isKeyguardLocked, awake)) {
            leaveLock()
            tellPage(UnlockProof.open(keyguardLocked = false))
            return
        }
        // The app is not over the lock screen, or the screen is off, so nobody
        // is looking at it. A prompt put up now would wait for the next
        // unlock, whatever that was for.
        if (!overLock || !awake) return tellPage(UnlockProof.cancelled())
        // The prompt is already up for these words: the user pressed
        // "Unlock and send" while the server still looked at them.
        if (unlocks.asking) return
        val authenticates = keyguard.isDeviceLocked
        val request = unlocks.ask()
        covering?.let { showCover(Assist.asked(it), coverDetail) }
        val failed = {
            if (unlocks.failed(request)) {
                backedOut()
                tellPage(UnlockProof.cancelled())
            }
        }
        onceDrawn {
            // Given up in the meantime.
            if (!unlocks.waitsFor(request)) return@onceDrawn
            keyguard.requestDismissKeyguard(
                this,
                object : KeyguardManager.KeyguardDismissCallback() {
                    override fun onDismissSucceeded() {
                        if (!unlocks.succeeded(request)) return
                        leaveLock()
                        tellPage(JSONObject().put("type", "unlocked").put("was", UnlockProof.was(authenticates)))
                    }

                    override fun onDismissCancelled() = failed()

                    override fun onDismissError() = failed()
                },
            )
        }
    }

    // Runs `then` once the cover as it is now is on the screen. Android's
    // prompt goes over what the screen showed when it was asked for, so the
    // words would otherwise stay in the colours it makes hard to read.
    private fun onceDrawn(then: () -> Unit) {
        var done = false
        val once = Runnable {
            if (!done) {
                done = true
                then()
            }
        }
        cover.viewTreeObserver.registerFrameCommitCallback { cover.post(once) }
        cover.invalidate()
        // If nothing is drawn, the prompt still comes.
        cover.postDelayed(once, DRAWN_WAIT_MS)
    }

    // The unlock is no longer waited for, so one that comes later sends
    // nothing. Answers whether one was waited for.
    private fun unlockGivenUp(): Boolean {
        if (!unlocks.over()) return false
        backedOut()
        return true
    }

    // Android's prompt has gone and the phone is still locked: the cover's
    // buttons can be pressed again.
    private fun backedOut() {
        covering?.let { showCover(Assist.backedOut(it), coverDetail) }
    }

    // A page is about to send words the gesture heard, and asks for the
    // signature that shows the server the phone is unlocked. Android lets
    // the key sign only while it is, and the app does not ask it to while
    // Android says the phone is locked or its screen is off
    // (UnlockProof.prove). The signing can take a moment in the phone's
    // secure chip, so it has a thread of its own.
    private fun proveUnlock(message: JSONObject) {
        val asked = UnlockProof.asked(message) ?: return
        val keyguard = getSystemService(KeyguardManager::class.java)
        val power = getSystemService(PowerManager::class.java)
        val bytes = UnlockProof.signed(server.origin, asked.nonce, asked.text)
        Thread {
            val signature = UnlockProof.prove(
                locked = { !UnlockProof.inUse(keyguard.isDeviceLocked, power.isInteractive) },
                sign = { unlockKey.sign(bytes) },
                pause = { Thread.sleep(UnlockProof.RETRY_MS) },
            )
            runOnUiThread {
                if (signature == null) {
                    // The key may be gone or be a new one. The connection tells the server which it is.
                    ConnectionService.tellState(this)
                    tellPage(UnlockProof.failed(asked.id))
                } else {
                    tellPage(UnlockProof.answer(asked.id, server.origin, signature))
                }
            }
        }.start()
    }

    private fun tellPage(message: JSONObject) {
        page?.postMessage(message.toString())
    }

    // The phone is unlocked, or the app has gone: the cover goes, and the
    // app no longer shows over the lock screen.
    private fun leaveLock() {
        overLock = false
        ConnectionService.leave.over()
        deviceLocked = false
        setShowWhenLocked(false)
        setTurnScreenOn(false)
        cover.visibility = View.GONE
        coverPage(false)
        covering = null
        coverDetail = null
        barIcons(dark = null)
        web.removeCallbacks(unanswered)
        if (presentWatched) {
            unregisterReceiver(present)
            presentWatched = false
        }
        updateBack()
    }

    // Puts what lies under the cover out of reach of keyboards and screen
    // readers, and gives it back.
    private fun coverPage(covered: Boolean) {
        if (covered && !web.covered) pageFocused = web.hasFocus()
        web.covered = covered
        // A box that had the keyboard when the phone locked gets it back with
        // the window, over the cover, unless the app says to hide it.
        if (covered) window.insetsController?.hide(WindowInsets.Type.ime())
        unreachable.importantForAccessibility =
            if (covered) View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS else View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
        unreachable.descendantFocusability =
            if (covered) ViewGroup.FOCUS_BLOCK_DESCENDANTS else ViewGroup.FOCUS_BEFORE_DESCENDANTS
        if (!covered && pageFocused) web.requestFocus()
        if (!covered) pageFocused = false
    }

    // How the dictation stands, on the screen over the lock screen. The
    // page's text is shown only where it is the words to send or what went
    // wrong; a draft the box held is never shown there.
    private fun showCover(state: Assist.Cover, detail: String?) {
        if (!overLock) return
        if (state == Assist.Cover.CLOSE) {
            moveTaskToBack(true)
            return
        }
        coverTitle.text = getString(
            when (state) {
                Assist.Cover.STARTING -> R.string.assist_starting
                Assist.Cover.LISTENING -> R.string.assist_listening
                Assist.Cover.WRITING -> R.string.assist_writing
                Assist.Cover.UNLOCK_TO_SEND -> R.string.assist_unlock_to_send
                Assist.Cover.NOT_SENT -> R.string.assist_not_sent
                Assist.Cover.DRAFT -> R.string.assist_draft
                Assist.Cover.NOTHING -> R.string.assist_nothing
                Assist.Cover.FAILED -> R.string.assist_failed
                Assist.Cover.LOGIN -> R.string.assist_login
                Assist.Cover.LONG -> R.string.assist_long
                Assist.Cover.UNSURE -> R.string.assist_unsure
                Assist.Cover.ASKING -> R.string.assist_asking
                Assist.Cover.ANSWER -> R.string.assist_answer
                Assist.Cover.CLOSE -> R.string.assist_failed
            }
        )
        coverWords.text = when {
            state.words && assist.words != null -> "\u201c${Assist.fitted(assist.words.orEmpty(), state)}\u201d"
            // Until the first words are heard, or with no live text.
            state == Assist.Cover.LISTENING -> getString(R.string.assist_listening_detail)
            state == Assist.Cover.FAILED || state == Assist.Cover.ANSWER -> assist.detail(state, detail)
            else -> null
        }
        coverWords.textSize = if (coverWords.text.length <= Assist.LARGE_CHARS + 3) 26f else 20f
        // Android dims the screen under its prompt, and the light theme's
        // colours are too close to each other to be read through that.
        val prompt = unlocks.asking || state == Assist.Cover.UNLOCK_TO_SEND
        cover.setBackgroundColor(getColor(if (prompt) R.color.cover_prompt else R.color.surface))
        val ink = getColor(if (prompt) R.color.cover_prompt_ink else R.color.cover_ink)
        coverTitle.setTextColor(ink)
        coverWords.setTextColor(ink)
        barIcons(dark = if (prompt) false else null)
        coverWords.visibility = if (coverWords.text.isNullOrEmpty()) View.GONE else View.VISIBLE
        coverButtons.removeAllViews()
        for (button in Assist.buttons(state, unlocks.asking)) {
            coverButtons.addView(
                Button(this).apply {
                    text = getString(
                        when (button) {
                            Assist.Button.STOP -> R.string.assist_stop
                            Assist.Button.UNLOCK -> when (state) {
                                Assist.Cover.UNLOCK_TO_SEND, Assist.Cover.NOT_SENT, Assist.Cover.UNSURE, Assist.Cover.ASKING ->
                                    R.string.assist_unlock_send
                                Assist.Cover.ANSWER -> R.string.assist_ask_joseph
                                else -> R.string.assist_unlock
                            }
                            // With an answer shown there is nothing left to send.
                            Assist.Button.DISCARD ->
                                if (state == Assist.Cover.ANSWER) R.string.assist_done else R.string.assist_discard
                            Assist.Button.DONE -> R.string.assist_done
                        }
                    )
                    setOnClickListener { pressed(button) }
                },
                LinearLayout.LayoutParams(WRAP_CONTENT, WRAP_CONTENT),
            )
        }
        covering = state
        coverDetail = detail
        cover.visibility = View.VISIBLE
    }

    // The status bar's icons, dark or light, or as the theme has them.
    private fun barIcons(dark: Boolean?) {
        val night = resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK == Configuration.UI_MODE_NIGHT_YES
        WindowCompat.getInsetsController(window, window.decorView).isAppearanceLightStatusBars = dark ?: !night
    }

    private fun pressed(button: Assist.Button) {
        if (button != Assist.Button.STOP) stopAnswer()
        when (button) {
            Assist.Button.STOP -> tellPage(JSONObject().put("type", "assist-stop"))
            Assist.Button.UNLOCK -> unlock()
            Assist.Button.DISCARD -> {
                tellPage(JSONObject().put("type", "assist-discard"))
                moveTaskToBack(true)
            }
            Assist.Button.DONE -> moveTaskToBack(true)
        }
    }

    // Whether Joseph is the phone's digital assistant, for the settings.
    private fun tellAssistant() {
        val held = getSystemService(RoleManager::class.java).isRoleHeld(RoleManager.ROLE_ASSISTANT)
        tellPage(JSONObject().put("type", "assistant").put("held", held))
    }

    // An app cannot make itself the assistant: the user chooses it in
    // Android's settings. This opens the page for that, or the default apps.
    private fun openAssistantSettings() {
        for (action in listOf(Settings.ACTION_VOICE_INPUT_SETTINGS, Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS)) {
            try {
                startActivity(Intent(action))
                return
            } catch (_: ActivityNotFoundException) {
                // The next one.
            }
        }
    }

    // The screen over the conversation while the phone is locked. A tap
    // anywhere on it stops the listening, as a tap on the page's panel does.
    // Everything is at the top: the lower part is where Android's prompt
    // shows the fingerprint sensor.
    private fun coverView(): View {
        val padding = (24 * resources.displayMetrics.density).toInt()
        // The theme's text colours are faint on the cover's colour, so the
        // words have an ink of their own (CoverContrastTest checks it).
        coverTitle = TextView(this).apply {
            textSize = 22f
            gravity = Gravity.CENTER
            setTextColor(getColor(R.color.cover_ink))
            setTypeface(typeface, Typeface.BOLD)
        }
        coverWords = TextView(this).apply {
            textSize = 26f
            gravity = Gravity.CENTER
            setTextColor(getColor(R.color.cover_ink))
            setPadding(0, padding / 2, 0, padding)
        }
        coverButtons = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER
        }
        return LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER_HORIZONTAL or Gravity.TOP
            setPadding(padding, padding, padding, padding)
            ViewCompat.setOnApplyWindowInsetsListener(this) { view, insets ->
                val edges = insets.getInsets(
                    WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()
                )
                view.setPadding(
                    padding + edges.left,
                    padding * 2 + edges.top,
                    padding + edges.right,
                    padding + edges.bottom,
                )
                insets
            }
            setBackgroundColor(getColor(R.color.surface))
            isClickable = true
            setOnClickListener { if (covering == Assist.Cover.LISTENING) pressed(Assist.Button.STOP) }
            visibility = View.GONE
            addView(coverTitle, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            addView(coverWords, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
            addView(coverButtons, LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT))
        }
    }

    private fun toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_LONG).show()

    // A short double tick when the gesture's dictation starts listening, so
    // the user knows to speak without looking. It is a buzz, not a tone,
    // which the microphone would hear as speech.
    private fun buzz() {
        val vibrator = getSystemService(VibratorManager::class.java)?.defaultVibrator ?: return
        if (!vibrator.hasVibrator()) return
        vibrator.vibrate(VibrationEffect.createPredefined(VibrationEffect.EFFECT_DOUBLE_CLICK))
    }

    private companion object {
        const val CAPTURES = "captures"

        /** In the activity's own preferences: the battery question has been put once. */
        const val ASKED_TO_STAY_AWAKE = "asked-to-stay-awake"

        /** The tag of the assistant gesture's lines in Android's log. */
        const val ASSIST_LOG = "JosephAssist"

        /** How long the unlock waits for the cover to be drawn, at most. */
        const val DRAWN_WAIT_MS = 250L

        /** How long the page has to hear that it is about to be stirred. */
        const val STIR_AFTER_MS = 100L
    }
}
