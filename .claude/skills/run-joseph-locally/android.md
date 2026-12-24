# Try the Android app

Read this only when the change touches `android/`, `assets/js/android.js` or something a page does only inside the app. It assumes an isolated server on port 4610, started as in [SKILL.md](SKILL.md). [docs/android.md](../../../docs/android.md) covers building, installing and `joseph phone adb-connect`; this adds what an agent needs to drive the app.

Use the emulator unless the change needs real hardware: the Keystore's secure chip, battery and Doze, the tailnet, the hardware keys, the maker's own keyboard. It needs nobody's permission and cannot reach the phone.

## Build and unit tests

```sh
cd android
nix-shell --run 'gradle testDebugUnitTest --rerun assembleDebug -Pjoseph.url=http://localhost:4610 -Pjoseph.debug.suffix=.dev'
```

- `joseph.debug.suffix=.dev` makes a separate app, `io.github.garth.joseph.dev`, with its own login. Always pass it. Without it you replace the user's own debug build.
- The APK is `app/build/outputs/apk/debug/app-debug.apk`, in `android/`.
- Without `--rerun` Gradle can answer from its cache and run nothing. The results are in `app/build/test-results/testDebugUnitTest/`, one XML file for each class: check their timestamps and counts. `gradle -q` prints nothing at all when it passes.
- For one class, `gradle testDebugUnitTest --rerun --tests '*BackoffTest*'`. `--tests` does not work with `gradle test`.
- There is no Robolectric, so a unit test cannot use Android's own classes. Put the logic in a class without them and test that.
- When a page begins to rely on something new in the app, raise `versionName` in `android/app/build.gradle.kts`. The page tells old apps apart by it.

## The emulator

It needs `/dev/kvm`. The first run downloads several GB. Do all of this in one shell, with the root from SKILL.md:

```sh
cd android
nix-shell --arg emulator true
export ANDROID_AVD_HOME=/tmp/j.Ab12/avd ANDROID_ADB_SERVER_PORT=5038 ANDROID_SERIAL=emulator-5580
mkdir -p $ANDROID_AVD_HOME
echo no | avdmanager create avd -n joseph -k 'system-images;android-37.0;google_apis;x86_64' -d pixel_7
setsid emulator -avd joseph -port 5580 -no-window -no-audio -no-boot-anim -no-snapshot -gpu lavapipe \
  > /tmp/j.Ab12/emulator.log 2>&1 < /dev/null &
adb wait-for-device
until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = 1 ]; do sleep 2; done
```

`ANDROID_ADB_SERVER_PORT` gives you an adb server of your own that does not know about the phone. Set it and `ANDROID_SERIAL` at the start of every later command. It takes about 45 seconds to boot.

## A real phone

- Ask the user every time (`request_input` in a Joseph task) before you open an app, tap, type or take a screenshot, and say what you will do and for how long. A yes covers that one session, never a later task or a second go. Have the server and the build ready before you ask, so that the phone is not kept waiting.
- Drive the test app only, `io.github.garth.joseph.dev`, logged in to the isolated server with a one-time code. Never the app in use, and never real credentials.
- Before **every** input, run the `front` check below. If it fails, stop: the user has picked the phone up or it has locked. Do not try to unlock it; ask.
- Change no setting on the phone, the network included, unless the user agreed to that change.
- A screenshot can catch a notification or something else of the user's. Delete one that does, and do not describe it.
- `joseph phone adb-connect`, run without `dev/isolated-env.sh`, connects to the phone the live server knows. It only reads an address from that server. If it cannot connect, ask the user to check Wireless debugging. Then set `ANDROID_SERIAL` to the phone's line in `adb devices`, and leave `ANDROID_ADB_SERVER_PORT` unset.
- Keep the phone's address and name out of commits, pull requests and this repository.

## Install and log in

```sh
adb install -r android/app/build/outputs/apk/debug/app-debug.apk
adb reverse tcp:4610 tcp:4610
adb shell am start -W -n io.github.garth.joseph.dev/io.github.garth.joseph.MainActivity
```

The server listens on 127.0.0.1 only; `adb reverse` lets the app reach it. `dev/app-page.mjs` runs JavaScript in the app's page, and it can log in with no typing. Get a code from the isolated server with `bin/joseph login` (it looks like `ABCD-1234`), then:

```sh
node dev/app-page.mjs "const f = document.querySelector('#code-form');
  f.querySelector('[name=\"login[code]\"]').value = 'ABCD-1234'; f.requestSubmit()"
node dev/app-page.mjs 'return [location.pathname, !!document.querySelector(".phx-connected")]'
```

The second should print `/` and `true` after a few seconds.

## Drive it

Ask the page where a thing is, and tap there. The page fills the screen, so a position in the page times `devicePixelRatio` is one on the screen.

```sh
front() {
  adb shell dumpsys window | grep -q isKeyguardShowing=false &&
    adb shell dumpsys window | grep mCurrentFocus | grep -q io.github.garth.joseph.dev/
}
at() {
  node dev/app-page.mjs "const r = document.querySelector('$1').getBoundingClientRect();
    return [r.x + r.width / 2, r.y + r.height / 2].map(n => Math.round(n * devicePixelRatio)).join(' ')" | tr -d '"'
}
front && adb shell input tap $(at textarea)     # in zsh: ${=$(at textarea)}
front && adb shell input text 'two%swords'
adb exec-out screencap -p > /tmp/j.Ab12/app.png
```

- Look at a screenshot after each step. A permission question or an open dialog takes the next tap.
- For Android's own dialogs, `adb shell uiautomator dump /sdcard/ui.xml` gives the positions. Remove the file afterwards.
- A click made by `dev/app-page.mjs` is not the user's touch to the page. Vibration, sound and anything else that needs one works only after `adb shell input`.
- The page can stop answering while the app is behind another or the screen is off. Bring it to the front first.
- The assistant key (`KEYCODE_ASSIST`) does nothing while the screen is off.
- Whether the app keeps its connection shows on the phone, not in the page: `adb shell ss -tnio` lists its sockets with the times of the last packets.
- To switch the network off for a while, start the whole sequence on the phone with `adb shell "setsid sh -c '...' >/dev/null 2>&1 &"`. Wireless adb drops with the network, and this carries on without it, so it must end by switching the network on again.
- After a restart, Wireless debugging has a new port and may be off, and the phone is out of reach until it is unlocked. Connect again, repeat `adb reverse`, and reload the page.

## Leave it clean

On either one, with the same `ANDROID_SERIAL`:

```sh
adb uninstall io.github.garth.joseph.dev
adb reverse --remove tcp:4610
```

On a phone, finish with `front && adb shell input keyevent HOME` before the uninstall. For the emulator, with `ANDROID_ADB_SERVER_PORT=5038` set:

```sh
adb emu kill
adb kill-server     # yours on 5038; without the variable this stops everyone's
```
