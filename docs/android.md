# The Android app

`android/` in the repository is an Android app that shows Joseph's web app and adds what a browser tab does not give it on a phone. It needs Android 14 or later. So far it does this:

- It opens the server it was built for and nothing else. A link to any other site opens in the phone's browser.
- For the server's host it trusts the certificate authority it was built with and no other, so a server behind a private CA works without adding that CA to the phone.
- The attach button offers the camera beside the phone's files. The camera takes one photo for each press, and several files can be chosen at once.
- Other apps can share files and text to Joseph. They land in the message box of the conversation, or of the session page if that is the page showing, and are sent when you send the message.
- A file the server offers as a download is saved to the phone's Downloads.
- When the server cannot be reached, the app says so and offers to try again.
- Back closes whatever is open over the page before it goes back a page: a picture or document on show, an overlay from the header (workspaces, history, memory, schedules, settings, widgets, plan usage), the menu or the list of topics, the one opened last first.
- The microphone button in the message box works, once the server has [dictation](dictation.md) turned on. Android asks the first time whether Joseph may record audio, and the app lets only the server's own pages use the microphone.
- The page fills the whole screen. The conversation and the task list scroll under the clear status bar and navigation bar, and the header and the message box stay clear of them. This needs Android System WebView 136 or later, which an up-to-date phone has; with an older one the app keeps the page below the status bar and above the navigation bar. An app built before 11 December 2026 keeps the page clear of the bars, so build and install it again to get this.

It has no notifications yet ([#51](https://github.com/garth/joseph/issues/51)). Until it has, keep the web app installed from the browser for those. The rest of what is planned for the app is in [#46](https://github.com/garth/joseph/issues/46).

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

`gradle assembleDebug` writes `android/app/build/outputs/apk/debug/app-debug.apk`. A debug build is a different app to the phone (`io.github.garth.joseph.debug`), so it can sit beside a release build. `gradle assembleRelease` writes a release build, signed when a keystore is given and unsigned when not. Keep the keystore outside the repository and outside the vault.

`gradle test -Pjoseph.url=http://localhost:4000` runs the app's unit tests.

## Installing it and logging in

Install the file with adb, over USB or over the network:

```sh
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
```

Open the app. It shows the login page. Run `joseph login` on the server and type the short code into the page, as for an installed web app: the app keeps its own cookies, so a link opened in the phone's browser does not log it in. The password works too, if one is set.

The app is then listed under **Settings** as "Joseph app on Android", and logging it out there logs the app out.

## When the page cannot connect

The server's sockets accept only its own address (`url`, or `http://<host>:<port>`) and those listed in `origins`, each matched exactly: scheme, host and port. A page opened at any other address loads but never connects, so nothing on it works. The server lists the addresses it accepts in every page, and a page opened at another one says so in a box at the top, naming both addresses. In a browser, open the page at the address it names, or add the address you used to `services.joseph.origins` (`JOSEPH_ORIGINS`). In the Android app, the box names the address the app was built for: build it again with `-Pjoseph.url=` set to the address the server names, or add the app's address to `services.joseph.origins`.

A server run from a checkout in development accepts every origin, so it never shows the box.

## Trying it against a development server

An `http` address is allowed for the host in `joseph.url` and for no other, which is how the app reaches a server run from a checkout. With the phone attached over adb:

```sh
adb reverse tcp:4000 tcp:4000
gradle assembleDebug -Pjoseph.url=http://localhost:4000
```
