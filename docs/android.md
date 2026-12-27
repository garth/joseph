# The Android app

`android/` in the repository is an Android app that shows Joseph's web app and adds what a browser tab does not give it on a phone. It needs Android 14 or later. So far it does this:

- It opens the server it was built for and nothing else. A link to any other site opens in the phone's browser, and so does a link to a task's files (`/files/...`): a page, PDF or video an agent made opens in the browser, which needs its own login to Joseph (see [Log in](using.md#log-in)). The browser keeps that login for 60 days. A file's download link stays in the app and saves the file to Downloads. A `mailto:`, `tel:`, `sms:` or `geo:` link opens in the app that takes it, and an `intent:` link opens the app it names, as it would from Chrome.
- For the server's host it trusts the certificate authority it was built with and no other, so a server behind a private CA works without adding that CA to the phone.
- The login page can scan the QR code from `joseph login` with the phone's camera (**Scan QR code**, from version 0.4.0). Android asks the first time whether Joseph may take pictures, and the app lets only the server's own pages use the camera. A phone without a camera can still install the app.
- The attach button offers the camera beside the phone's files. The camera takes one photo for each press, and several files can be chosen at once. Android asks for the camera here too if it has not been allowed yet; if you refuse, only the files are offered.
- Other apps can share files and text to Joseph. They land in the message box of the conversation, or of the session page if that is the page showing, and are sent when you send the message.
- A file the server offers as a download is saved to the phone's Downloads.
- When the server cannot be reached, the app says so and offers to try again.
- Back closes whatever is open over the page before it goes back a page: a picture or document on show, an overlay from the header (workspaces, history, memory, schedules, settings, widgets, plan usage), the menu or the list of topics, the one opened last first.
- The microphone button in the message box works, once the server has [dictation](dictation.md) turned on. Android asks the first time whether Joseph may record audio, and the app lets only the server's own pages use the microphone.
- Joseph can be the phone's digital assistant. Holding the power button then opens the conversation with a dictation already running, over the lock screen too (see [Joseph as the phone's assistant](#joseph-as-the-phones-assistant) below). From version 0.4.1.
- Joseph's replies can be read aloud in the server's voice, when "Read replies aloud on this device" is on in the settings (see [Reading replies aloud](using.md#reading-replies-aloud)), also with another app in front, and a reply to the assistant gesture with the screen off. From version 0.6.0.
- Volume down, volume up or a wired headset's button can be held to dictate, when chosen under "Push-to-talk on this device" in the settings (see [Push-to-talk from a key or a button](dictation.md#push-to-talk-from-a-key-or-a-button)). A Flic button is planned in [push-to-talk-plan.md](push-to-talk-plan.md).
- The page fills the whole screen. The conversation and the task list scroll under the clear status bar and navigation bar, and the header and the message box stay clear of them. This needs Android System WebView 136 or later, which an up-to-date phone has; with an older one the app keeps the page below the status bar and above the navigation bar. An app built before 11 December 2026 keeps the page clear of the bars, so build and install it again to get this.
- It keeps a connection of its own to the server open while it is closed, once you have turned that on (see [Connecting the phone](#connecting-the-phone) below), and notifications arrive over it.

The rest of what is planned for the app is in [#46](https://github.com/garth/joseph/issues/46).

## Building it

The app is built with Gradle, inside the repository. It is not an output of the flake. On a machine with Nix, `android/shell.nix` brings a JDK, Gradle and the Android SDK, from the nixpkgs revision the flake is locked to:

```sh
cd android
nix-shell
gradle assembleDebug -Pjoseph.url=https://joseph.example -Pjoseph.ca=/path/to/ca.crt
```

Entering the shell accepts the Android SDK's licence. Without Nix, install JDK 21, Gradle 9 and the Android SDK (platform `android-37.0` and build tools 37.0.0) and set `ANDROID_HOME`.

The app is built for one server. The settings below are given with `-P` on the command line or as lines in `android/local.properties`, which git ignores.

| Setting | What it is |
| --- | --- |
| `joseph.url` | The address the phone reaches the server at, for example `https://joseph.example`. Required. It must be one of the origins the server accepts (see [When the page cannot connect](#when-the-page-cannot-connect)). |
| `joseph.ca` | The certificate of a private CA, as a PEM file, when the server's certificate comes from one. Leave it out for a certificate from a public CA. Give the certificate only, never the CA's key. |
| `joseph.keystore` | A keystore to sign a release build with. |
| `joseph.keystore.password`, `joseph.key.alias`, `joseph.key.password` | The keystore's password, and the key's name and password. |
| `joseph.debug.suffix` | The ending of a debug build's application ID, `.debug` unless given. With another, such as `.dev`, a debug build for a development server sits beside the debug build for the server you use, as an app of its own with its own login. A debug build is named after its ending, such as "Joseph debug" or "Joseph dev", so the copies can be told apart in the launcher and in Android's list of digital assistants. |

`gradle assembleDebug` writes `android/app/build/outputs/apk/debug/app-debug.apk`. A debug build is a different app to the phone (`io.github.garth.joseph.debug`), so it can sit beside a release build. `gradle assembleRelease` writes a release build, signed when a keystore is given and unsigned when not. Keep the keystore outside the repository and outside the vault.

`gradle test -Pjoseph.url=http://localhost:4000` runs the app's unit tests.

## Installing it and logging in

Install the file with adb, over USB or over the network:

```sh
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
```

Open the app. It shows the login page. Run `joseph login` on the server, then press **Scan QR code** and point the phone at the terminal, or type the short code into the page. The app keeps its own cookies, so a link opened in the phone's browser does not log it in. The password works too, if one is set.

The app is then listed under **Settings** as "Joseph app on Android", and logging it out there logs the app out.

## Connecting the phone

The pages the app shows are logged in, but they stop when the app is closed. For what the app does in the background it keeps a connection of its own to the server, which you turn on once:

1. In the app, open **Settings** (in the menu) and find **This phone**. The section is only there inside the app.
2. Press **Connect this phone**. Android asks whether Joseph may show notifications, and, the first time, whether it may run in the background without battery restrictions. Allow both: the first shows the connection's own notification, and without the second Android may put the connection to sleep while the phone is idle.
3. The section then says "Connected since" and a time, and the list of logged-in browsers marks the app as "app connected".

While it is on, Android shows a permanent, silent notification, "Connected to Joseph", or "Not connected to Joseph since" a time while the server cannot be reached. To hide it, long-press it and turn off the "Connection to Joseph" category. The connection goes on either way. The app reconnects by itself when the network or the server comes back, and starts the connection again after the phone restarts, once the phone has been unlocked.

With the phone connected, notifications are on. Joseph's messages and requests for your decision arrive as Android notifications while no page is in use on any device, as they do in a browser, and a press on one opens the conversation or the task's page in the app. A login from another device arrives too, whether or not a page is in use, and a press on it opens the settings (see [When a new device logs in](using.md#when-a-new-device-logs-in)); it stays until you dismiss it. A notification clears itself once you have read the conversation on any device, or the decision has been made. A message sent while the phone could not reach the server arrives when it can again, unless it has waited more than a day.

**Notifications on this device**, in the settings inside the app, has **Send a test** and **Turn off**. If it says Android does not let Joseph show notifications, allow them for Joseph in the phone's own settings. Android lists two categories for the app, "Messages from Joseph" and "Decisions", and either can be silenced there.

## Where the phone is

Joseph can ask the phone where it is, when you ask it for something that needs that. It is off until you turn it on:

1. In the app's settings, under **This phone**, press **Let Joseph ask**. The app asks you itself whether Joseph may.
2. Android then asks for the location, and after that sends you to its own settings to choose **Allow all the time**. The connection answers while the app is closed, and Android only lets it read the location then with that choice.

After that the section says "On". If it says Android does not allow it, or only while the app is open, change that on the app's page in the phone's settings. The phone also has to be allowed to show notifications, the "Phone access" kind among them: it gives Joseph its location only when it can show you that it was read, and the section says so when it cannot. A question about the weather is the exception, below.

Joseph asks one phone only: the one whose app was connected first. If you have connected the app on more than one device, the others say which one that is. To move it, disconnect the first in its app.

The same switch lets the server ask for the weather's sake. When you ask the locked phone about the weather with the assistant gesture and name no town, the app gives about where it is, to a kilometre or so. It is used for that forecast only. No notification is shown, and it works with notifications blocked. This happens only when the server has [quick answers](dictation.md#quick-answers-at-the-lock-screen) turned on, and [The weather](dictation.md#the-weather) says what is sent. A switch you turned on before app version 0.5.0 covers it too, so press **Stop letting Joseph ask** if you do not want it.

Each time Joseph itself reads the location, the phone shows a notification, "Joseph read this phone's location", one for each read, and from the second in an hour it says how many there were. It is one fix on request. The server asks the phone at most once a minute and six times an hour, and the phone itself gives its location at most every half minute and twelve times an hour, so asking cannot be turned into a track. **Stop letting Joseph ask** turns it off again, at once even for a request that is waiting, and so does disconnecting the phone.

What is kept: the server keeps no record of where the phone was. Joseph's log records that it asked and how accurate the answer was, never the place, and the times of the last hour's requests are kept to hold the limits. The place itself is in what Joseph has read, though. It goes to the model Joseph runs on, it stays in Joseph's transcript on the server like the rest of that conversation, and what Joseph then says about it stays in the conversation's history like any other message. Joseph is told to say where you are in words and not to repeat the coordinates unless you ask for them.

## adb to the phone

Android's Wireless debugging listens on a port that changes each time it is switched on, so the address for `adb connect` used to be looked up on the phone. With the phone connected, the app finds the port itself and tells the server, and this connects with nobody looking anything up:

```sh
joseph phone adb-connect
```

It runs `adb connect` with the address the phone reported, asking the phone afresh first when its app is connected. `joseph phone adb-address` prints the address alone, for a script: `adb -s "$(joseph phone adb-address)" shell`. Both are for a person or a task on the server's own machine, like `joseph login`. The **This phone** section of the settings shows the address and when the phone said it.

What this does not do:

- It does not pair. The phone has to trust this machine's adb key first, which is done once by hand: on the phone, **Developer options**, **Wireless debugging**, **Pair device with pairing code**, and on the server `adb pair <address>:<port>` with the code shown. Turn on **Disable adb authorisation timeout** in Developer options as well, or Android forgets a key that has gone unused for seven days.
- It does not switch Wireless debugging on. After the phone restarts, and after it leaves the Wi-Fi it is allowed on, switch it on again on the phone. The app reports the new port when the phone is next unlocked, and `joseph phone adb-connect` asks for it anyway.
- The server connects to nothing by itself. Only the command does, when it is run.

The server does not take the app's word for whose address it is, since a report is only as trustworthy as the login behind it. It takes an address only when it knows it as the phone's by its own means: it asks the tailnet (`tailscale status --json`) and the address has to belong to another node whose system is Android. So a report cannot point `adb` at the server itself, at another machine or outside the tailnet. If the server cannot run `tailscale`, name the phone's addresses in `JOSEPH_PHONE_ADDRESSES` instead, or no address is taken at all. The first app to report a phone's address keeps it: a second login that reports the same phone is not believed until the first is logged out, and **Settings** shows which device the address comes from. A phone set up with a fixed port (`adb tcpip 5555`, or a persistent one on a build that allows it) is reported the same way.

**Disconnect** in the same section stops it, once you have confirmed in a question the app itself puts. Logging the app out, from the app or from **Settings** on another device, stops it too, and after logging in again you press **Connect this phone** again.

What makes this safe to leave on: the app proves who it is with a key that is made inside the phone's Android Keystore and cannot be copied out of it, the server stores only the public half, and nothing secret is sent when the app connects. The key belongs to the app's login, so logging the app out makes it useless.

The app has to reach the server at an address the server knows as its own: `url`, or one listed in `origins`. The app signs that address when it connects, and a server that does not know it refuses the connection.

A proxy in front of the server has to pass the websocket at `/app/socket`, as it does the web app's own. The server sends something every 45 seconds, so nginx's default limit of 60 seconds on an idle connection (`proxy_read_timeout`) is enough.

## Joseph as the phone's assistant

From version 0.4.1 the app can be the phone's digital assistant, the app that holding the power button opens. An app cannot choose itself, so you choose it once on the phone:

1. Open **Settings**, **Apps**, **Default apps**, **Digital assistant app**, and choose Joseph under **Default digital assistant app**. The settings page inside the app has a button, **Open Android's settings**, that goes there, and says whether Joseph is chosen.
2. Open **Settings**, **System**, **Gestures**, **Press and hold power button**, and choose **Digital assistant** (on some phones the setting is under **Power button**). Otherwise holding the button shows the power menu.

The names are those of a Pixel and can differ a little on other phones. Server-side [dictation](dictation.md) has to be on, since the words are turned into text on the server.

Hold the power button until the app opens, then let go. The app opens on the conversation and starts a dictation in the message box, and the phone gives a short double buzz when it is listening; speak, and stop. Android does not tell an app when the button is let go, so the dictation ends when you have been quiet for a second and a half after speaking, or when you tap the panel above the box. If nothing is said within eight seconds, it ends with nothing, and after thirty seconds it ends whatever it hears, keeping the words in the box unsent, so talk nearby cannot keep it going. The words go into the box, and then:

- If the box was empty and the phone is unlocked, the words show at the end of the conversation for three seconds, with a bar that fills up like a file's upload, and are sent when it is full. **Don't send**, a touch on the box or a key stops it and leaves the words to edit, and **Send now** sends at once. Locking the phone, leaving the app or starting another dictation stops it too.
- If the box was empty and the phone is locked, the app covers the conversation with a screen of its own, which shows your words as you speak, and then asks Android to show the unlock. Once you have unlocked, the same countdown runs, and the words are sent if you do nothing. If you back out of the unlock, nothing is sent, and the screen keeps the words and offers **Unlock and send** or **Don't send**. Pressing the power button at any point before the words are sent means stop, and so does the screen going off by itself: the app's screen goes, the words wait in the message box, and unlocking the phone afterwards sends nothing.
- A lock screen that asks for nothing, one that a swipe dismisses or that a trusted place or watch holds open, counts as an unlocked phone: the lock screen goes and the three-second countdown runs. So while a trusted place or watch holds the phone open, or if you only use a swipe, someone else holding it can send to Joseph by voice.
- Android can wait a while after the screen goes off before it locks the phone, and until then it counts the phone as unlocked. A gesture on a dark phone in that time is treated as one on an open phone: the words go to the conversation after the countdown, with no unlock and no [quick answer](dictation.md#quick-answers-at-the-lock-screen), and anyone holding the phone can send them. To close the gap, open the settings of the screen lock, set **Lock after screen timeout** to **Immediately** and turn on **Power button instantly locks**.
- If the box was empty, the phone is locked and the server has [quick answers](dictation.md#quick-answers-at-the-lock-screen) turned on, the app's screen shows your words under "One moment…" while the server looks at them. A short request that needs nothing of yours, such as a sum, the time, the weather or a question of general knowledge, is answered there under "Quick answer", with no unlock, and is read aloud if replies are read aloud on this device. **Done** closes the screen and drops the question, and so does the screen going off. Either way, Android's lock screen is there next, to unlock as usual. A fingerprint sensor under the screen stays dark while the answer shows, because Android turns it off while an app covers the lock screen. **Ask Joseph** unlocks and sends the question to Joseph. Any other request goes on to the unlock, as in the bullet above. From version 0.5.0.
- If the words were hard to hear, or are only a phrase such as "Thank you." that speech recognition makes up from background noise, they are kept in the box unsent, with a note to check them. Over the lock screen the app's screen shows them with **Unlock and send** and **Don't send**.
- If the box already held a draft, or files are attached, or something was shared into the box while you spoke, the words are added to it and nothing is sent. Over the lock screen the draft is never shown. Words that an earlier request left in the box are not a draft, unless you have changed them: the next request clears them.

On Android 15 and later, with the phone [connected under **This phone**](#connecting-the-phone), the server does not take the app's word for the unlock. The app keeps a key that Android lets it use only while the phone is unlocked, and signs the words with it as they are sent; the server sends them to Joseph only if the signature is right. **This phone** in the settings says whether the phone does this. If the phone cannot show that it is unlocked, the words stay in the box with "Not sent", and you can send them yourself. If that happens every time, disconnect the phone under **This phone** and connect it again, which makes a new key. A phone on Android 14, or one that is not connected under **This phone**, sends as before.

For each message the gesture sends, the server's log has one line: the device, whether the words came signed, whether the phone was locked at the gesture and whether the unlock that let them go was needed. It has none of the words:

```
Assistant gesture: a send from device 4f1c2d9e-0000-4000-8000-000000000000 was accepted (signed=yes locked_at_gesture=no unlock_was=open)
```

`locked_at_gesture` is `yes`, `no` or `unsaid`, which is what an app older than 0.5.0 or a browser leaves it. `unlock_was` is `locked` when you had to unlock before the words were sent, `open` when the phone was already unlocked, or `unsaid`. Both are what the app told the page, kept for the record: the server decides nothing by them. A message you send yourself from the box, such as after "Not sent", gets no line.

The conversation is never shown over the lock screen: only the words you have just said, the state of the dictation and a quick answer, which is made without the conversation. If the app has to log in, or cannot reach the server, the screen says so and offers **Done**; Back goes back to the lock screen.

Only Android itself can start this. The app takes the gesture only while it is the phone's digital assistant and when Android's system interface (SystemUI) sent it, so another app, or adb, cannot start a dictation by opening Joseph, and opening Joseph from the recent apps does not start one either.

## When the page cannot connect

The server's sockets accept only its own address (`url`, or `http://<host>:<port>`) and those listed in `origins`, each matched exactly: scheme, host and port. A page opened at any other address loads but never connects, so nothing on it works. The server lists the addresses it accepts in every page, and a page opened at another one says so in a box at the top, naming both addresses. In a browser, open the page at the address it names, or add the address you used to `services.joseph.origins` (`JOSEPH_ORIGINS`). In the Android app, the box names the address the app was built for: build it again with `-Pjoseph.url=` set to the address the server names, or add the app's address to `services.joseph.origins`.

A server run from a checkout in development accepts every origin, so it never shows the box.

## Trying it against a development server

An `http` address is allowed for the host in `joseph.url` and for no other, which is how the app reaches a server run from a checkout. With the phone attached over adb:

```sh
adb reverse tcp:4000 tcp:4000
gradle assembleDebug -Pjoseph.url=http://localhost:4000
```
