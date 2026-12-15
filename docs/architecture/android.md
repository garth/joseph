# The Android app: build notes

The Kotlin WebView wrapper in `android/`, the page's side of its message channel, and the server's side of the connection the app keeps (`Joseph.Phone`).

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

Building and installing the app is in [android.md](../android.md).

## The Android app

### The build and the Kotlin side

The Android app, `android/`: phase 1 of issue #46, a Kotlin WebView wrapper.
It is built with Gradle in that folder and is not a flake output; `android/shell.nix` gives a JDK, Gradle and the Android SDK from the nixpkgs revision in `flake.lock`, and sets `aapt2FromMavenOverride` because the aapt2 Gradle downloads does not run on NixOS.
An app is built for one server: `joseph.url` and `joseph.ca` (`-P` or `android/local.properties`) are turned by the `serverResources` task in `android/app/build.gradle.kts` into the network security configuration, which trusts that CA alone for that host and allows `http` only for that host.
The launcher icon is an adaptive icon whose foreground is `priv/static/icons/icon-512.png`, copied at build time and inset 22% so that the coat takes about two thirds of what a launcher's mask shows; its monochrome layer (`ic_launcher_monochrome.xml`) repeats the coat's outline from `icon.svg` at the same size, so change the two together.
`Server.kt` holds what needs no Android and is unit-tested (`gradle test`): which links stay in the app, and the addresses of shared files.
`MainActivity.kt` is the WebView, the file chooser with the camera, the share target and the unreachable screen; `Share.kt` reads a share from its intent and takes only `content:` addresses that are not the app's own; `PageView.kt` is the WebView, which holds back a loss of window focus while a finger is down and reports the end of a touch the page lost (`TouchFocus.kt`, unit-tested); `Downloads.kt` saves downloads itself.
The app is edge to edge: `enableEdgeToEdge()` with no contrast band behind three-button navigation, and the root view padded for the keyboard alone, so the WebView passes the bars and the cutout to the page as `env(safe-area-inset-*)` (Android System WebView 136 and later; `SafeArea.kt` decides, and pads for the bars as well with an older one).
The app adds `JosephAndroid/<version>` to the User-Agent, which `JosephWeb.Auth.device_name/1` and `inApp/1` in `assets/js/android.js` look for.

### The page's side: shares, Back and the origin warning

That file is the page's side of `window.JosephAndroid`, a message channel the WebView gives only to the server's origin: the page says `hello`, the app offers a share, the page fetches its files from `/.joseph-app/share/<id>/<n>` (answered by the app, never by the server), uploads them through the `Attach` hook and says `taken`.
Back closes what is open over the page before it leaves it: the document and image viewers, the header overlays (`OverlayPanel`, `WidgetsPanel`, `UsagePanel`, through each one's close button), the phone's menu and the topic list (`followOpen/4`, which watches the attribute their JS commands change) report to one stack (`assets/js/viewers.js`, `layer/2`), the page says `viewers` with whether any is open (the name kept for installed apps), and while one is the app's Back sends `back`, the page closes the topmost and answers `back-unhandled` if none was open by then (`Back.kt` decides, unit-tested; the app forgets the stack at each page start).
In a browser on a touch screen, outside the app, `layer/2` also takes a `CloseWatcher` where there is one (Chrome on Android), so the back gesture closes an overlay without touching the history; the viewers, modal dialogs, get that from the browser.
An origin the server's sockets refuse (`JosephWeb.Origins`) shows `#origin-warning` at the top of the page, naming both origins: `JosephWeb.Origins.for_page/1` lists them in the `joseph-origins` meta tag only where `check_origin` is that module's (a release, not development) and `assets/js/origin_check.js` compares `location.origin`, with words for the app (rebuild with `-Pjoseph.url`) and for a browser.
The app has no notifications (#51): `obstacle()` in `assets/js/notifications.js` answers `"app"` there.
It can keep a connection of its own to the server open in the background (`Joseph.Phone`, below), which they are to use.
`joseph.debug.suffix` gives a debug build another application ID, so one for a development server can sit beside the one in use.
It compiles against API 37 and targets 36.
Issues #51 to #56 hold what is planned.
Checked by hand on the Pixel on 2026-12-09 against a development server; nothing runs the app's tests from `mix test`.

## The app's own connection: `Joseph.Phone`

`Joseph.Phone`: the Android app's own connection to the server, the first part of `docs/android-phone-plan.md` (issues #51, #53 and #55; Garth's decisions of 2026-12-15 are at its end, and its location track is deferred).
The app's pages log in with a cookie; its native code proves who it is with a P-256 key pair made in the Android Keystore (`Identity.kt`, StrongBox where there is one, not tied to the screen lock).
`enrol/3` stores the public key (X.509 SubjectPublicKeyInfo in Base64, exactly the 26-byte P-256 prefix and a point that is on the curve) in `app_keys` for a device, one for each device at most and a key for one device only (`{:error, :key_in_use}`), and is called only by the settings overlay, which is logged in as that device: the `Phone` hook (`assets/js/phone.js`, on `#phone`, "This phone", in `JosephWeb.SettingsComponent`, drawn only once the app has answered) passes `connection-state`, `connect`, `app-key`, `enrolled`, `disconnect` and `disconnected` between the settings and the app through `onApp/2` and `tellApp/1` in `assets/js/android.js`, and sends its events with `pushEventTo(this.el, ...)`.
A component hears no broadcast, so `SettingsComponent.on_mount/4` subscribes the page to `Phone.topic/0` and passes `{:phone_changed, device_id}` on with `send_update` (`phone_changed: true`).
`JosephWeb.AppSocketController` serves `GET /app/socket` with no pipeline, refuses any request with an `Origin` header (every browser's has one) and upgrades to `JosephWeb.AppSocket`, a `WebSock` handler whose moduledoc has the protocol: the server sends `challenge`, the app answers `auth` with its public key, the origin it reaches the server at and an ECDSA signature over `Joseph.Phone.signed/2` (`joseph-app-auth-v1`, the origin and the nonce, joined by line feeds; `Protocol.signed` in Kotlin builds the same), and the server says `ready` with the device the key is enrolled for.
The app names no device: `authenticate/4` finds it from the key, and takes only an origin `JosephWeb.Origins.allowed?/1` does, so a development server reached at another address needs that address in `config :joseph, :origins`.
Before `ready` the server takes one `auth` within ten seconds and nothing else, a message is 64 KB at most in one frame or in pieces (`max_fragmented_message_size`, which Bandit otherwise allows 8 MB of), the process's heap is capped, and at most 32 connections may be waiting (`Phone.waiting/1`, `answered/0`).
Once it knows the device the handler subscribes to the device's `Joseph.Auth.live_socket_id/1` topic and `Phone.device_topic/1` and then asks `Phone.current?/1` again, so revoking the device, or replacing or forgetting its key, closes the connection at once; it asks again every 30 seconds.
`current?/1` answers `:unknown` when the key cannot be read, and the connection then closes with 1013, at once after a change of key and after three rechecks in a row otherwise (a test puts its own function under `:current`).
Each connection has a number (`Phone.connected/2`), and of two of one device the lower closes, so two that open together do not close each other.
Close codes: 4001 refused (the app forgets its key), 4002 replaced, 1013 when the key could not be read or too many are waiting (which says nothing about the app), 1008 for a broken protocol, 1009 for a message too big.
The server sends a websocket ping every 45 seconds, since an arriving packet wakes a sleeping phone and nginx drops a connection idle for 60.
Open connections are in the duplicate registry `Joseph.Phone.Registry`; `status/1` and `statuses/0` feed the settings.
Timings and limits are `config :joseph, :phone` (`ping`, `auth_timeout`, `recheck`, `idle_timeout`, `unknown_limit`, `max_waiting`), which the tests change.
A key shows the same holder is back, not that it is the phone, since any logged-in page can enrol one: key attestation was weighed and left out (the plan says why), so what arrives over the connection is checked as a logged-in session's word.
On the phone, `ConnectionService` is a foreground service of type `specialUse` holding one OkHttp websocket, started again by `BootReceiver` after a restart and an update and by the activity's `onStart`, with a start Android refuses caught; it acts on a close code once, as soon as it hears it, forgets the key only on 4001 or when the Keystore says it has none (`Identity.held()`, never on a Keystore that did not answer), and opens a new connection when the default network changes.
`MainActivity` does not act on a page's message alone where it would cost the connection, since every page of the origin has the bridge, the editor's included: it asks in a dialog of its own before it disconnects or replaces a key, takes `enrolled` only for the key it offered last and still holds, and deals with one `connect` at a time.
`Protocol`, `Backoff` and `Connection` need no Android and are unit-tested.
`test/joseph/phone_test.exs` and `ProtocolTest.kt` share one key and signature made by Java, so each side checks what the other makes; `test/joseph_web/app_socket_test.exs` plays the app with `Mint.WebSocket` over a real port (the server speaks first, so its first frame can arrive with the answer to the upgrade; `raw_frame/3` writes fragments), and `Joseph.PhoneHelpers` in `test/support` makes keys and signatures.
Nothing travels over the connection yet: notifications (#51), the adb address (#55) and "where am I now" (#53) are the next parts of the plan.
Checked on the Pixel on 2026-12-15 with a second debug build (`-Pjoseph.debug.suffix=.dev`) against a dev server behind `socat` TLS with a throwaway CA given as `joseph.ca`: StrongBox key, connect, a process killed in the background, an update, the server going and returning, Disconnect, and a revoke.
Not checked there: a restart of the phone, Doze, battery, a network change, nginx.
The dev server binds 127.0.0.1 only, so the phone reached it through a forwarder on the tailnet address, and the test app was driven over adb with `uiautomator dump` for positions (ask Garth before driving any app).
