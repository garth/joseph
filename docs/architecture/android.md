# The Android app: build notes

The Kotlin WebView wrapper in `android/` and the page's side of its message channel.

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
It compiles against API 37 and targets 36.
Issues #51 to #56 hold what is planned.
Checked by hand on the Pixel on 2026-12-09 against a development server; nothing runs the app's tests from `mix test`.
