# Push-to-talk: keys, app buttons and the Flic Duo

*Status, 17 December 2026: phase 1 (a key in the page) is built and so is the app's bridge for buttons the page cannot hear. Phase 2 (the Flic Duo) is planned here and waits for the button. Phases 3 and 4 are as [issue #114](https://github.com/garth/joseph/issues/114) has them.*

Issue #114 holds the whole plan: hold a Bluetooth button to dictate into the message box and let go to stop, with the speech turned into text by the server's Whisper as for the microphone button. Garth ordered a Flic Duo on 12 December 2026 and had not received it when this was written. This page records what was built before it came, where the build differs from the issue, and the steps for the Duo.

## 1. What is built

**Phase 1, a key in the page.** `assets/js/ptt.js` listens on the whole page for one key. Its first keydown starts a dictation, or takes over one that a tap on the microphone started, and its keyup stops it. The keyboard's repeats change nothing. The key goes no further than that listener, so it types nothing in the box and the terminal on a session page never sees it. The window losing focus, or the page being hidden, counts as letting go. Escape still throws a dictation away, and nothing is sent unless the user sends it. With no message box on the page the key passes as usual.

The key is chosen on each device, in the settings overlay ("Push-to-talk on this device"), and kept in the browser's localStorage. It is off until a key is chosen (it was F13 at first): F13 suits a pedal, since no laptop has it, so it types nothing, and a foot pedal or a macro pad can be set to send it. The list also offers F14, F15, Scroll Lock, Pause, Page Down, Page Up and Play/Pause, and "Use another key" takes the next key pressed. Enter, Space, Escape, Tab, the modifiers and every key that types a character are refused.

This differs from the issue in two ways. The keys are handled in a module of their own, which drives the `Dictation` hook through two new methods (`holdDown` and `holdUp`), so that a key and an app button share one path. And the choice is kept in the browser and not on the server, because it belongs to the device and its buttons, and a server-side setting would need a table for devices' preferences that nothing else needs yet.

**The app's bridge.** Android's WebView never gives a page the volume keys or a wired headset's button. Inside the app the settings also offer Volume down, Volume up and a wired headset's button. The page tells the app which one with `ptt-key` (only while a message box is on the page), the app catches it in `MainActivity.dispatchKeyEvent`, and it tells the page `{type: "ptt", down, source}` once on the press and once on the release (`PushToTalk.kt`, unit-tested). The page treats that exactly as a key it heard itself. A Flic button will send the same message with `source: "flic"`. When the app goes to the background, everything held is released, since no release would come then.

The app also sets `mediaPlaybackRequiresUserGesture` to false on its WebView. A dictation started by a message from the app begins with no touch on the page, and without this the page's audio might wait for one. Whether that is enough for the `AudioContext` the capture uses is one of the things to check on the phone (section 4).

**Not built.** A `MediaSession` in the app. A Bluetooth headset's play/pause (AVRCP) goes to the active media session and not to the window, so the app hears it only if it holds one, and holding one would take the media keys from the music player. It can be added as another source of the same `ptt` message if it is wanted.

## 2. The Flic library, and why it is not in the build yet

Task #114's brief allowed a Flic dependency behind a flag if that was simple. It was left out until the Duo arrives.

**The library.** [flic2lib-android](https://github.com/50ButtonsEach/flic2lib-android) by Shortcut Labs, version 2.1.1 when this was written. It is plain Java, needs Android 4.4 (API 19) or later, and needs no Flic app, account or key.

**The licence.** A zlib-style licence ("Copyright (c) 2019 Shortcut Labs AB"): it may be used, changed and shipped in any app, free or paid, as long as the notice stays with the source and the origin is not misstated. That fits the app. Keep the library's `LICENSE` beside it if the source is vendored.

**How it is distributed.** Only through JitPack, as `com.github.50ButtonsEach:flic2lib-android:2.1.1`. JitPack builds a library from its GitHub repository when it is first asked for, so what arrives depends on that build, and Gradle has no checksum for it here. `android/settings.gradle.kts` sets `FAIL_ON_PROJECT_REPOS`, so JitPack would have to be added to the repositories for the whole build.

**What its manifest adds.** The library's manifest is merged into the app's: `BLUETOOTH` and `BLUETOOTH_ADMIN` (up to API 30), `ACCESS_FINE_LOCATION` with `maxSdkVersion="30"`, `BLUETOOTH_SCAN` with `neverForLocation`, and `BLUETOOTH_CONNECT`. The app already asks for fine location for "where am I now", and the merged `maxSdkVersion` would take that away on Android 12 and later, so the app's own entry needs `tools:remove="android:maxSdkVersion"`.

**Why not a flag.** A flag would still have to add JitPack to every build, switch source sets so that the code referring to the library compiles only with it, and keep the merged permissions out of the build without it. None of that could be tested without the button, and the bridge already gives the library a place to plug in. When the Duo arrives the library goes in for real, tested on the device, and a flag is not needed.

**Getting it reproducibly.** Either pin JitPack to the tag and add Gradle's dependency verification (`gradle/verification-metadata.xml`) with the checksum of the artefact first downloaded, or vendor the library's source at the 2.1.1 tag into `android/flic2lib/` as a Gradle module of its own, with its licence. Vendoring keeps the build off JitPack altogether and is the safer of the two.

**Contact with Flic's servers.** The library checks for firmware updates with Flic's backend when a button connects, and may update a button's firmware. Garth should decide whether that is acceptable; the library's source shows whether it can be turned off.

## 3. Wiring the Duo (phase 2)

1. Add the library (section 2), with `tools:remove` on the fine location permission.
2. Initialise it once, in an `Application` subclass: `Flic2Manager.initAndGetInstance(applicationContext, Handler(Looper.getMainLooper()))`. The app has no `Application` class yet, so add one and name it in the manifest.
3. A pairing screen in the app, reached from the settings section "Push-to-talk on this device" through a new `ptt-pair` message (the page asks, the app opens its screen):
   - ask for `BLUETOOTH_SCAN` and `BLUETOOTH_CONNECT` first, since the library throws a `SecurityException` without them;
   - tell the user to put the button in pairing mode as Flic's instructions say, then call `startScan(Flic2ScanCallback)`; `onComplete` gives `RESULT_SUCCESS` and the button, or a failure such as `FAILURE_BUTTON_NOT_IN_PAIRABLE_MODE` (50) to explain;
   - list the paired buttons (`getButtons()`) with a button to forget each (`forgetButton`), and show `FAILURE_TOO_MANY_APPS_CONNECTED` (15) as "the button has too many apps connected" if it comes.
4. Connect every paired button when the activity starts (`connect()`), and disconnect when it stops, until phase 3 keeps them in a service (`disconnectOrAbortPendingConnection()`).
5. Add a `Flic2ButtonListener` to each button and override `onButtonEvent(button, event)` only. For an event of class `EVENT_CLASS_UP_OR_DOWN`:
   - drop it if `PushToTalk.stale(event.wasQueued, button.readyTimestamp, event.timestamp)`;
   - for the big button (`BUTTON_NUMBER_BIG`), `if (pushToTalk.press("flic", down))` post `{type: "ptt", down, source: "flic"}` to the page, as `tellPushToTalk` in `MainActivity` does for a key;
   - leave the small button (`BUTTON_NUMBER_SMALL`) until its mapping is decided (section 5).
6. On `onDisconnect`, release a held press (`press("flic", false)` and tell the page), so that a button that drops mid-hold stops the dictation.
7. The page needs no change: `ptt.js` already takes `source: "flic"` and drives the dictation from it.

## 4. To check on the phone

- A dictation started by the volume key in the app records at once: the `AudioContext` starts without a touch, with `mediaPlaybackRequiresUserGesture` off. If not, the fallback is to keep the context open between presses, or to record natively in the app.
- The same for a Flic press, and how long a press takes to reach the page, with the screen on and off.
- Holding a keyboard-only button (a pedal or a macro pad sending a key the page lists) in Chrome on Android, in the app and in Safari on an iPhone. Android has no F13 key code, so a pedal sending F13 probably reaches no page on Android; Page Down or Scroll Lock are the keys to try there.
- Whether the Flic app and Joseph's app can both hold the Duo at once.
- Volume down in the app: the volume does not change while push-to-talk has it, and does again when the choice is changed or there is no message box.

## 5. For Garth to decide

- The small button: send, or cancel while the big one is held, as the issue suggests, or something else.
- Whether the library's contact with Flic's servers for firmware is acceptable.
- JitPack with a pinned checksum, or the library's source vendored into the repository.
- Whether the app should hold a `MediaSession`, so that a Bluetooth headset's play/pause button can be held to dictate, at the cost of the media keys while the app is open.
- Whether push-to-talk should stay off until a key is chosen (since 19 December 2026; before that Right Option on a Mac, Right Control elsewhere and Volume down in the app were in use with nothing chosen, and F13 before them), and whether a press should go on taking over a dictation that a tap started.
