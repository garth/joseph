# Android app: the phone's own connection, notifications, the adb address and location

*Status, 15 December 2026: the connection, notifications, the adb address and "where am I now" are built; the location track was deferred, and Garth dropped it on 27 December 2026. The build order near the end says what each part became.*

The plan for issues [#51](https://github.com/garth/joseph/issues/51) (native notifications), [#55](https://github.com/garth/joseph/issues/55) (the adb address) and [#53](https://github.com/garth/joseph/issues/53) (location), which all need a way for the Android app and the server to reach each other while the app is closed. It was written on 14 and 15 December 2026 and Garth accepted its recommendations on 15 December 2026. Section 7 lists what he decided. Section 6 says what is built.

## 1. Transport

Decided: a foreground service in the app that holds one websocket to the server over the tailnet. Requests from the server to the phone (a location fix) and reports from the phone (adb status) use the same connection, so #53 and #55 need no second channel.

- UnifiedPush moves the same foreground service into a second app (ntfy) and adds an ntfy server to run. It carries pushes one way only, so a location request would still need a channel of ours.
- FCM is the only one of the three that reliably wakes a phone in deep Doze. It needs a Firebase project, Google's library in the app and a service account on the server. It is left out, and can be added later as a wake-up with no content if the measurements below come out badly.

Battery and Doze: the service keeps the process alive, and Android's network policy exempts a process with a foreground service from Doze's network block (to confirm on the Pixel). The CPU sleeps and an arriving packet wakes it, so the server sends the keep-alive pings, about every 45 seconds to stay under nginx's default 60-second idle limit, and the phone runs no timer of its own. The app asks once to be exempt from battery optimisation. The cost is a permanent silent notification ("Connected to Joseph") and some battery that I cannot quote: it has to be measured on the Pixel over a day, with `dumpsys deviceidle force-idle` for Doze. The unknown is Tailscale, whose own behaviour in Doze decides whether packets arrive at all.

When the tailnet is down, the service reconnects on every change of network and with a backoff, its notification says "Not connected since 14:02" without alerting, and the server keeps undelivered notifications for 24 hours and sends them on reconnect.

The websocket client is OkHttp, the app's first library outside AndroidX. It follows Android's trust settings, so the private CA applies to it as it does to the WebView.

## 2. How the app authenticates

Decided: a key pair in place of a token. The app makes an EC P-256 key in the Android Keystore, in StrongBox on the Pixel and not exportable. The private key never leaves the phone's secure chip and the server stores only the public key, so no secret crosses the wire and none can end up in a log.

- Issuing. In the settings inside the app, "Connect this phone" has the page ask the app for its public key over the existing `window.JosephAndroid` channel, which only the server's origin gets, and hand it to the server as the device it is logged in as. The key is stored against that device row. There is no second login.
- Connecting. `GET /app/socket` is a plain websocket outside the `:browser` pipeline. The server sends a random challenge, the app answers with its public key, the server's address and a signature over that address and the challenge, and the server finds the device from the key and checks the signature. A request that carries an `Origin` header is refused, so no web page can open the socket.
- Revoking. The key belongs to the device, so the existing revoke (the settings, or logging out) covers it. The socket listens on the device's disconnect topic as the editor's websocket does, closes at once, and looks the device up again every 30 seconds. The app then deletes its key and stops the service.

As first written, the app named its device and signed the device's ID. The review of the first pull request changed that: the app is known by its key, and the server's address is in what it signs.

### What the server takes from the connection

A key shows that the same holder is back, not that the holder is the phone: any logged-in page can enrol one, made by the app or by a script. Android's key attestation, checked at enrolment, would prove the key lives in the secure hardware of a phone running this app. It was weighed after the review and left out, for these reasons:

- It only stops someone who already has a logged-in session, and such a session can already have Joseph start tasks that run commands on the server. A false phone adds nothing to that.
- It needs the attestation certificates parsed, Google's roots and their revocation list fetched and kept, and the app's signing certificate pinned, which for a debug build is the building machine's own.

So everything that arrives over the connection is treated as the word of a logged-in session and checked:

- An adb address (#55) is taken only when the server itself knows it as the phone's: a node of the tailnet whose system is Android, by `tailscale status --json`, or an address the configuration names. The range alone is not enough, since the server's own address and every other node's are in it, and something there could pose as the phone's adb. The first app to report a phone's address keeps it, so a later enrolment cannot take it over. This was tightened after the review of the third pull request.
- A location (#53) is passed on as what the phone said, with nothing done on the strength of it. Which phone is asked is the app enrolled first, never one chosen by what an app says, and the phone is asked only so often.
- Sizes and rates are limited on the server whatever the app sends.

If the server ever has more than one user, or sessions that cannot start tasks, attestation is worth taking up again.

The alternative that was turned down, a random token encrypted with a Keystore key, is a little less code, but it is a bearer secret sent on every connect.

## 3. The server's side

- A new context, `Joseph.Phone`: the app keys (a new table), the connected apps, a small outbox table for undelivered notifications (24 hours), the last status report, and requests to the phone with a time limit.
- `Joseph.Push.Notifier` stays as it is and still decides when. `Joseph.Push.notify/2` gains the app as a second kind of delivery beside Web Push. So the same two events notify: Joseph said something, which covers task reports and questions, and a task needs a permission decision. The holding back while a page is in use, the catch-up, the skip for a device that already shows the news and the masking of secrets are all unchanged. The WebView's pages already report presence under the same device.
- Notifications that no longer matter are cleared by themselves, which Garth confirmed as a requirement on 15 December 2026. The server sends a withdrawal over the socket and the app cancels the notification: a message's when the conversation is opened or read on any device, and a permission request's when it is decided or expires. A withdrawal for a phone that is offline waits in the outbox, and it removes an undelivered notification from the outbox so that it never arrives.
- Web Push in browsers can only do part of this. A page that opens on a device can close that device's own notifications through the service worker (`getNotifications()` and `close()`), with no push, and pull request 2 adds that. Clearing them on another device would need a push that shows nothing, and browsers do not allow it: a subscription is made with `userVisibleOnly: true`, Chrome shows its own "This site has been updated in the background" notice when a push shows none, and Safari can drop the subscription after a few. So a browser's notification on a device that is not opened stays until it is dismissed. The Android app does not have this limit.
- Android notification channels: Messages from Joseph, Decisions, Connection (the service's own, silent) and later Phone access. `POST_NOTIFICATIONS` is asked for when the switch is first turned on. A press opens `/` or the session's page in the app. The first version has no Allow and Deny buttons on the notification.
- The settings page's `"app"` state goes. Inside the app the page gets a "This phone" section with the switches and the state of the connection.

## 4. Location (#53), revised twice on 15 December 2026

Deferred. Garth decided on 15 December 2026 to skip the location track for now ("lets skip the gps logging for now"), so nothing in this section is part of the present work except "Where am I now", which is still an open question. The track design is kept here for later.

The goal is a continuous private record of where the phone was, good enough to geotag photos from a camera with no GPS. Garth carries the Pixel when photographing, and the track must be removed from the phone once it has synced. Joseph's model does not need to read it.

### Recommendation

Build the track into the Joseph app and send it over the socket. The requirement to remove synced data from the phone changes my earlier recommendation of GPSLogger with Syncthing, because neither of them can do it safely.

### Why the simple route no longer fits

- Syncthing has no way to send a file and then drop it from the sender. A file deleted on the phone is deleted on the Mac and on joseph unless they are set to ignore it.
- `ignoreDelete` on the receiving folders does that, and its documentation says "This option should normally be set to false. Changing it is not recommended", because each side can then show the other as up to date when it is not. The supported alternative is Trash Can versioning on the receivers with `cleanoutDays` 0, which keeps every file the phone deletes for ever in `.stversions`. The documentation does not say whether that works in a Receive Encrypted folder.
- Something on the phone would still have to do the deleting. Neither GPSLogger nor the Syncthing app does. It would be a script (Tasker or Termux) that asks Syncthing's REST API whether the other device has everything (`/rest/db/completion` for that folder and device) and then deletes every file but today's. That is a third part to keep working, and a mistake in it loses data silently.
- GPSLogger's upload targets (SFTP, FTP, ownCloud, Dropbox, Google Drive, email, OpenStreetMap, custom URL) upload the file at intervals, and nothing in its documentation deletes a file after an upload. Its "Log to custom URL" sends a request for each point and queues them while offline, which would leave no file on the phone, but the queue's size and retries are not documented, an issue about its offline caching is open, and this phone is offline for whole outings. It would also need a receiving endpoint written on joseph.

### The design

- Capture, in the connection service, with "Allow all the time". While still: no GPS, the significant-motion sensor armed (it is hardware and wakes the phone when it starts to move), fixes other apps ask for taken passively, and one low-power fix every 30 minutes. While moving: a fix every 30 seconds from Android's fused provider (Google's on this phone, reached through Android's own API with no library), a 15 m distance filter, batched by the chip and delivered every few minutes, and back to still after five minutes within about 50 m. A "recording now" mode started by hand for photo outings: every 5 seconds, GPS only, stopping itself after four hours unless extended. Off by default.
- On the phone the points are rows in the app's private database, each with a sequence number. With no SIM the phone is offline for a whole outing, so the buffer holds days if it has to.
- Upload and removal. When the socket is up, the app sends the rows up to a sequence number as one batch with an id. The server writes the batch to disk, syncs the file, and answers with the id and the SHA-256 of what it stored. Only on that answer does the app delete exactly those rows, in one transaction. Points recorded meanwhile have higher numbers and are not touched, so nothing is deleted while it is still being written, and there is no "today's file". A batch sent again after a lost answer is recognised by its id and stored once.
- On joseph, each batch is encrypted on the phone to a public key whose private half is not on joseph, and stored by day in a folder of its own (`JOSEPH_TRACK_DIR`), in no table, tool, transcript, vault or repository, with no retention limit and a delete by date range. The reason is as before: the server and every worker run as `garth`, so file permissions keep no worker out, and only a key that is not on joseph does.
- Joseph then holds the only copy. The folder has to be in the host's backups, and because it is ciphertext it can be copied anywhere, the Mac included, without exposing anything. The key is the other risk: lose it and the history is lost, so it is made once, kept in a password manager, and the settings page says so.
- Access: an export page in the web app, the same page in the Android app, that decrypts in the browser and saves GPX or GeoJSON for a date range. No tool of Joseph's reads the track.
- The plain alternative: store the batches unencrypted and let the server write the GPX. It is less code and has no key to lose, and any worker's shell could read the track.

### Battery, as estimates to be measured on the Pixel

Still, on the motion sensor: under 1% of the battery a day. Moving at 30 seconds: about 1 to 3% an hour. Recording at 5 seconds: about 4 to 8% an hour. A day with two hours of movement would be about 3 to 7%.

### Clock accuracy

The track is in UTC from the GPS fix and is never shifted. The camera's clock is corrected in the geotagging tool. At the start of an outing, photograph the phone's clock showing seconds, and again at the end of a long one. exiftool takes that directly, `-geosync="12:58:05@clock.jpg"`, and two such photos correct drift between them. A camera writes local time with no zone, so the tool also has to be told the camera's zone (`-geotime<${DateTimeOriginal}+01:00` in exiftool). exiftool interpolates between points up to 30 minutes apart by default. The app can show a page with the GPS time in large figures to photograph.

### Until it is built

GPSLogger can record to GPX files on the phone from today, so that outings in the meantime are not lost. Those files stay on the phone until they are copied off and deleted by hand.

### "Where am I now" for Joseph

Kept as its own switch, off by default, and apart from the track: `get_phone_location`, for `:coordinator` alone, one fix on request with a notification on the phone each time, and no fix when the phone cannot show one. The coordinates are in the tool's answer, so they reach the model's provider and stay in Joseph's transcript, and Joseph is told not to repeat them in what it writes. The phone is asked at most once a minute and six times an hour. It can be dropped without affecting the rest.

## 5. The adb address (#55), revised on 15 December 2026

The goal is narrow: the server always knows the address and port to give `adb connect`, so nobody looks it up. The wider status report of the first draft is dropped.

### How the app learns the port

- The app browses for the phone's own Wireless debugging advertisement, `_adb-tls-connect._tcp`, with Android's `NsdManager`. This is what `adb mdns` reads, and it is how Shizuku finds the port without root: it resolves the service, keeps it only if the host is one of the phone's own addresses, and confirms that something listens on that port on loopback. The system calls that give the port directly need `MANAGE_DEBUGGING`, which only system apps hold.
- Permissions: the app targets Android 16 (`targetSdk` 36), and for such an app local network access comes with `INTERNET`, on Android 17 too. When the target moves to 37 (#56) the app must ask for `ACCESS_LOCAL_NETWORK`, a runtime permission in the Nearby devices group.
- It needs Wi-Fi, since the advertisement is on the Wi-Fi network. Wireless debugging only runs there anyway.
- The app also tries `127.0.0.1:5555` and reports that port if adbd answers, which covers a fixed port at almost no cost.
- The tailnet address is the address in 100.64.0.0/10 on the phone's VPN interface.
- To check on the Pixel: that the browse finds the phone's own advertisement on LineageOS 24, and that the app can see Tailscale's interface.

### Wireless debugging or a fixed port

- Wireless debugging, as now: a new port each time it is switched on, only on a Wi-Fi marked as trusted, encrypted, and off after every reboot until it is switched on by hand. With the app reporting the port, the only manual step left is that switch after a reboot.
- `adb tcpip 5555`: a fixed port on every network, unencrypted and guarded by the adb key alone, and lost at every reboot. Bringing it back needs USB or a Wireless debugging connection, which itself needs the port looked up. On a stock phone it adds a step and saves none.
- `persist.adb.tcp.port=5555`, which #46 chose: a fixed port that survives reboots, but only on a `userdebug` build with rooted debugging such as LineageOS. If the Pixel still runs LineageOS, this is the most practical: set once, the address never changes, and the app has nothing to find. The price is that port 5555 is open on every network the phone joins.

Decided: the report is built for Wireless debugging, which is what the phone uses, and it also reports a fixed port if one is ever set. The Pixel runs stock Android.

### Report

The app sends `{address, port, kind}` over the socket when it connects, when the network changes, when the phone is unlocked, and when the server asks. Asking matters because switching Wireless debugging on changes nothing else the app can see. The server accepts only an address inside the tailnet's range and a port from 1024 up, so a report cannot point `adb` anywhere else.

### Server

- The latest address is kept with its time on the phone's row in `Joseph.Phone`, and the settings page shows it.
- `joseph phone adb-connect` asks the server for the address over the Unix socket, as `joseph login` does. The server asks the app for a fresh one, waits up to five seconds, and otherwise gives the stored one with its age. The command then runs `adb connect <address>:<port>` itself with a time limit and prints what adb said. `joseph phone adb-address` prints the address alone, for scripts. A task that needs the phone runs the command.
- No automatic connect. It would save a second, and it would keep a debugging session to the phone open all the time for every process on joseph. It can be a setting later.
- Pairing stays a manual step, done once: "Pair device with pairing code" on the phone and `adb pair` on joseph. Turn on "Disable adb authorisation timeout" in Developer options, or Android forgets a key that goes unused for seven days.

### Not included

The app could switch Wireless debugging back on after a reboot with `WRITE_SECURE_SETTINGS`, granted once over adb, which would remove the last manual step. #46 decided that the app does not switch debugging on, and Garth confirmed it on 15 December 2026.

## 6. Order of work

1. The key, the socket and the service: enrol, connect, reconnect, revoke, and the "This phone" section. Built: `Joseph.Phone`, `JosephWeb.AppSocket`, and `Identity`, `ConnectionService` and `Protocol` in `android/`. Checked on the Pixel on 17 December 2026 (below): Doze, a network change and a restart pass; battery restrictions and a restart without Tailscale's Always-on VPN fail; nginx not run.
2. Notifications (#51): delivery, the outbox, clearing, the channels and the press. Built: `Joseph.Phone.Outbox`, `Joseph.Push.withdraw/1`, `Notices` in `android/`, and `clearShown` for browsers. Checked on the Pixel before its review and again after it, when a number sent twice was shown once, turning notifications off cleared what was showing, and a notification Android would not show was acknowledged unshown. Checked again on 17 December 2026 with the phone locked and in Doze (below); the press in the shade got as far as the unlock.
3. The adb address (#55): the discovery and report in the app, the stored address, and the two `joseph phone` commands. Built: `Joseph.Phone.Adb`, and `AdbFinder`, `AdbProbe` and `Tailnet` in `android/`. Both checks of section 5 passed on the Pixel, before its review and again after it. A connect after Wireless debugging was switched off and on passed on 17 December 2026 (below).
4. "Where am I now" (#53). Built: `Joseph.Phone.Location`, Joseph's `get_phone_location`, and `Where` and `Locator` in `android/`. After its review: limits on how often the phone is asked on both sides, no fix without a notification, a notification for each read, a switch-off that stops a request in flight, and one pinned phone. Checked on the Pixel on 15 December 2026: the walk through the permissions, a fix with the app in front and in the background, the notification for each read, both limits, a switch-off during a request, and the refusals when a permission is taken away. A fix with the phone locked and in Doze passed on 17 December 2026 (below).

### Checks on the Pixel, 17 December 2026

Run over adb on the Pixel 8 Pro (Android 17, no SIM) against the installed debug build of 15 December, with the live server. Evidence came from logcat, `dumpsys`, and `ss` on the server for the app's socket. The phone's clock was about 2.7 s ahead of the server's.

The connection:

- [x] Doze. Forced deep idle (`dumpsys deviceidle force-idle`), first with the screen on (11:28 to 11:31) and then locked with the screen off (12:51 to 12:55). The same TCP connection stayed up throughout, with traffic about every 45 seconds.
- [x] A network change. The phone has no SIM, so Wi-Fi to mobile was not run. Wi-Fi was switched off for about 50 s and back on. The socket went quiet for 71 s and then carried on over the same TCP connection, because the tailnet address did not change, so the app did not need to reconnect.
- [x] A restart, with Always-on VPN set for Tailscale. Unlocked at 13:21:03.8, Always-on VPN started Tailscale at 13:21:04.0, `BootReceiver` started the connection at 13:21:14.9, and the server had the new socket by 13:21:17, with neither app opened. On the restart before that, Tailscale was opened by hand 6 s after the unlock and the app reconnected by itself 2 s after the boot broadcast.
- [ ] A restart without Always-on VPN: **fails**. Tailscale does not start by itself, so the app cannot reach the server until it is opened by hand. The first restart only came back once Garth opened Tailscale. The fix is a phone setting (Settings, Network and internet, VPN, Tailscale, Always-on VPN), now set; the app might say so in "This phone" when the server's name does not resolve.
- [ ] Battery restrictions: **fails**. Setting the app to Restricted (`RUN_ANY_IN_BACKGROUND` ignore, off the Doze allow list) demoted the foreground service at once, cut its network (`UnknownHostException`), froze the process and stopped the service a minute later. After the restriction was lifted the service stayed down until the app was opened. Android does this to a restricted app, so the app cannot prevent it. What it lacks is a way to notice: nothing in "This phone" says the app is restricted (`ActivityManager.isBackgroundRestricted()`), and nothing starts the service again once the restriction is lifted (`ConnectionService`, `MainActivity`). The app's own exemption from battery optimisation was in place.
- [ ] An nginx reload or restart: not run. It needs sudo on the server, and it was skipped.

Notifications:

- [x] The phone locked, in Doze. A message from Joseph, with the phone locked, the screen off and in forced deep idle since 12:51:20, was posted at 12:54:13.4 by the phone's clock, about 2 s after the location read before it, so within a few seconds of the server sending it. It woke the screen as a heads-up and showed with its text on the lock screen: the notification is `VISIBILITY_PRIVATE` and the phone's settings show private content.
- [ ] A press in the shade: partly. Pressing the notification on the lock screen raised the fingerprint bouncer, as Android does for a locked phone. Nobody unlocked it, so whether the press then opened the conversation was not seen.

The adb address:

- [x] A connect after Wireless debugging is switched off and on. Switched by its setting (`adb_wifi_enabled`) from adb, not by hand. While it was off, `joseph phone adb-connect` said that no adb was listening. Once it was on, the command found the new port (44135) at the first try. The same happened when Android restarted Wireless debugging itself after the Wi-Fi change (port 42429 to 37349). On this phone Wireless debugging stays on across a restart, with a new port each time.

"Where am I now":

- [x] A fix with the phone locked and in Doze. Joseph's `get_phone_location` at 12:54 gave a fused fix with an accuracy of 27.4 m within a few seconds, and the phone showed "Joseph read this phone's location".

The location track is deferred and has no pull request in this work. When it is taken up it is two more: capture, the buffer, the encrypted upload and removal on the server's answer; then the key's set-up, the export page and delete by date range.

## 7. What Garth decided

All on 15 December 2026.

- Transport: a foreground service with a websocket over the tailnet. FCM is left out for now.
- The app authenticates with a Keystore key pair and a challenge.
- OkHttp is the websocket client.
- Notifications that no longer matter are cleared automatically.
- The location track is deferred ("lets skip the gps logging for now"). When it is taken up, the phone carried is the Pixel, and track data is removed from the phone once it has synced.
- "Where am I now" is kept as an opt-in for `:coordinator` alone, off by default, with a notification on the phone at each read. A fix going to the model's provider is accepted.
- adb: the phone runs stock Android, so the app finds the Wireless debugging port (and checks 5555). `joseph phone adb-connect` connects on demand, with no automatic connect, and the app does not switch Wireless debugging back on.
- Debug builds may be installed on the Pixel with `adb install -r`.
