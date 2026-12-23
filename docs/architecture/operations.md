# Login, notifications, health and builds

Login and devices, Web Push and presence, the health check and metrics, the README screenshots and Nix.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

## Health, LiveDashboard and metrics: `JosephWeb.Health`

`JosephWeb.Health`: a plug in the endpoint, ahead of the request log, the session and the router.
`GET /health` answers 200 when the database answers `SELECT 1` and 503 when it does not, with no login and no log line.
LiveDashboard is at `/dashboard/live` in every environment, in the `:require_device` pipeline with `on_mount` `{JosephWeb.Auth, :device_only}` (which checks the device and tracks no presence, so it holds no notifications back), with `allow_destructive_actions` and the request logger off.
Its OS Data page needs `:os_mon`, which is in `extra_applications` and configured in `config/config.exs` (`memsup_system_only`), and its Ecto Stats page runs the fixed queries of `ecto_sqlite3_extras` on `Joseph.Repo` (`ecto_repos:` in the router).
`Joseph.ServerStatus` samples the host's CPU (`:cpu_sup.util/0`, which measures from the same process's previous call, so the first reading is thrown away) and memory every five seconds (`config :joseph, :server_status, interval:`, `nil` in tests), keeps the sample in ETS for `current/0` and broadcasts it; a reading that fails is `nil`, shown as a dash.
`JosephWeb.ServerStatusComponent` shows it in the header at every width, fed like `JosephWeb.NextScheduleComponent` by an `on_mount` in the `:device` live_session, and links to the OS Data page; the settings overlay ends with a link to `/dashboard/live`.
`Joseph.Metrics.measure/0`, run by the poller in `JosephWeb.Telemetry`, emits session counts by status, queued inputs and process mailbox lengths, and skips the database part on a passing database error, since the poller drops a measurement that raises.
The session and terminal processes set `Logger.metadata(session_id: ...)` in `init/1`, and the formatter prints it.
`priv/static/favicon.ico` holds 16, 32 and 48 pixel renderings of `icons/icon.svg`, so redraw it too when that changes.

## Login and devices: `Joseph.Auth`

`Joseph.Auth`: one user, logged-in browsers as devices.
`joseph login` (a request on the Unix socket with no session token) makes a one-time, five-minute login and shows it as a QR code, an address and a short code.
The code is typed into the login page, which is how an installed app logs in, since a phone keeps its cookies apart from the browser's.
The optional password is set in the settings overlay (`JosephWeb.SettingsComponent`), stored as a PBKDF2 hash, and guesses are slowed by `Joseph.Auth.Throttle`, a GenServer that hands out a ticket before each password or code is checked and counts it as wrong until the check succeeds, so guesses sent in parallel cannot get past the limit.
Waits are timed on the monotonic clock inside the throttle, and the count and the tickets in flight are copied to `:persistent_term`, so a crash of the throttle keeps both; a ticket it does not hold changes nothing.
A throttle that does not answer in time refuses the try unchecked (`{:error, :unavailable}`, "Try again shortly" from `JosephWeb.Auth.held_off_message/2`), and the caller gives back the ticket it chose.
A pasted link skips the throttle only when the whole input is one link with a 43-character token, and the settings overlay's check of the current password goes through it (`Joseph.Auth.check_password/1`).
A device that logged in by link may change the password freely; one that logged in by password must give it again.
Events record the device's ID as `device`.
A device's `method` is how it logged in: `link`, `code` (the short code typed on the login page, which is how the app logs in) or `password`; a pasted link is `link`. Rows from before `code` was recorded were set to `link_or_code` by a migration, since nothing records which of the two a login used (`login_links` keeps only that it was used), and `Joseph.Auth.how/1` says "with a login link or code" for them.
Every way in ends in `create_device/2`, which announces the device: a line in the server's log and `{:device_logged_in, device}` to whoever called `Joseph.Auth.subscribe/0`.
`JosephWeb.Auth`'s `on_mount(:require_device)` subscribes each page and shows `new_device_notice/1` as a flash (`#flash-info`) on every page but the new device's own, which is how a page in use is told, and the Android app while it is not connected for notifications (`Joseph.Phone.Outbox` carries the notice to one that is, see [android.md](android.md)).
A login that comes while the notice is still up is added to it ("2 new logins: …"), not put in its place: the hook keeps the devices shown in the `:new_logins` assign, and starts afresh once the flash is closed or another has replaced it.
When a page connects, which it does again after a lost connection, it also shows `Joseph.Auth.unseen_logins/1`: the other devices that logged in after this one and in the last 24 hours that it has not been shown, logged out since or not.
A login counts as shown once a page has had its notice on screen. With each notice the hook pushes `logins_shown` with the ids it holds and its text, and the Visibility hook (`assets/js/logins_seen.js`) sends the ids back as `logins_seen` once the page is on screen, at once or when it next is, if `#flash-info` still has that text. A notice that another message replaced in the background was not seen, and the next page to connect shows it. Only then does `Joseph.Auth.logins_seen/2` move `devices.logins_seen_seq`, past the oldest unseen logins as far as each is among the ids, so a page in the background, one whose connection went before the notice reached it, or one that saw a later login first leaves the rest for the next page. A page with nothing to show writes nothing.
`devices.login_seq` numbers the logins in the order they were recorded, given in the transaction that inserts the row, and both the seen mark and the notifier go by it. The time of a login is taken before its row is written, so a login can be recorded after one with a later time, and a mark that was a time could pass it by. The column `logins_seen_at` is what the release before used and is no longer read.
If Settings is open when another device logs in, the hook also sends the settings component `changed: [:devices]`, and the list of logged-in browsers gains the new one.
`:device_only` (LiveDashboard) does none of this, since LiveDashboard draws no flash; the next page of the app's own shows what it missed.
`Joseph.Auth.login_line/1` is the login in words, with the server's own facts first: "with the password at 14:32 CET on 15 December, from a browser reported as Chrome on Linux (ID 3f2a9c1b)". The name is `JosephWeb.Auth.device_name/1`'s reading of the User-Agent, which whoever logs in chooses, so it is given as what the browser reported, never as the device; it is masked all the same, and nothing of the link, code, password or address is in it.
The ID is `Joseph.Auth.short_id/1`, the first eight characters of the device's id, and Settings lists each browser with the same login time (`login_time/1`) and ID (`#device-<id>-login`, `#device-<id>-id`), so the one to log out can be found when two report the same name.
The time is on the clock of the devices logged in before this one, then the configured zone, then UTC. The zone is chosen when the login is recorded and kept with it (`devices.login_zone`, read by `Joseph.Schedules.Zone.before_login/1`), so the new device and any later one cannot choose the zone its warning is told in, and Settings goes on giving the time the notice gave. A login from before the column has the zone the devices before it last reported.
It detects and does not prevent: it announces a new device record. A copy of an existing device's session cookie, used from another browser, is that device, and announces nothing; only credentials bound to the browser that holds them would tell the two apart, and the server has none.
Each page also has a hidden `#push-claim` element with the PushClaim hook (`assets/js/notifications.js`), which once a page load sends this browser's push subscription as `push_claim`, and the `on_mount` hook files it under the current device (`Joseph.Push.subscribe/2`). A browser that lost its cookie and logged in again keeps its subscription, which the server otherwise went on keeping under the old device record: it was told of its own login, and logging out the old record silenced it while its switch still said on.
`test/joseph/auth_test.exs`, `test/joseph/push_test.exs` and `test/joseph_web/live/new_device_notice_test.exs` cover each route, the notification and the page.
The session cookie's options are worked out when the server runs (`JosephWeb.Endpoint.session_options/0`, used by the endpoint's `session/2` plug, which `JosephWeb.EditorProxy` calls too): `secure` when the endpoint's URL is HTTPS (`secure_cookie?/0`).
A session's cookie is only sent again when the session changes, so `JosephWeb.Auth.secure_cookie/2`, in the `:browser` pipeline alone, marks the session of a logged-in browser once (`"secure"`) to have it sent again.
The name stays `_joseph_key`; a `__Host-` name would log every device out.
`test/joseph_web/secure_cookie_test.exs` changes the endpoint's URL with `config_change/2`.

## Notifications and presence: `Joseph.Push`

`Joseph.Push`: Web Push written by hand on `:crypto` and Req (`Joseph.Push.Message`), with the VAPID key pair kept in the database.
`Joseph.Push.subscribe/2` takes a subscription only with a `p256dh` that is a point on P-256 (`Joseph.Push.Message.valid_key?/1`, which tries the key exchange) and an `auth` of 16 bytes. A subscription is filed by its endpoint: a new endpoint is inserted, the same device may give its own new keys, and another device takes it over only when it gives the keys the row already has (compared in constant time), as the same browser does after it logs in again; anything else is `{:error, :invalid_subscription}`, so a device that learns another browser's endpoint cannot move that browser's notifications to itself.
Each subscription is sent to apart (`deliver_one/2`): one whose message cannot be built is logged as a warning and counts as `:unsendable`, which is not tried again, and the others are still sent to.
`Joseph.Push.Notifier` sends a notification when Joseph says something to the user and when a permission request opens.
A message's body is masked with `Joseph.Secrets` and then cut to 300 characters, and one that cannot be checked within two seconds goes out as "New message from Joseph"; a permission request's task name and tool name are masked too.
`JosephWeb.Presence` tracks each open page by device, view, whether it is on screen (the `Visibility` hook) and when it was last touched (the `Activity` hook, `assets/js/activity.js`, which reports at most every 25 seconds while the page is used).
While any page is in use (on screen and touched within `config :joseph, :idle_window`, two minutes, `JOSEPH_IDLE_WINDOW`) the notifier sends nothing and holds the notification; when the last page in use stops counting it sends one catch-up for the messages no page in use showed and the permission requests still open.
When the user is away, a device that already has the news on screen is skipped.
A new device (`Joseph.Auth.subscribe/0`) is the exception: it is not held back while a page is in use. The notifier gathers new devices for `:grace` (10 seconds) and for at least `:interval` (a minute) after the last such notification, both under `config :joseph, :login_alert`, and sends one notification for the lot: "New login with the password", "At 14:32 CET on 15 December, from a browser reported as Chrome on Linux (ID 3f2a9c1b). …" for one, and for several "2 new logins" with the advice first. A notification of several names the first three by ID, way in and time, adds the names the browsers reported only when all of it fits in 300 characters, and counts the rest, so no ID is cut. It opens `/?settings=1`.
`Joseph.Push.Notifier.login_alerts/2` plans who is told what. Each device a notification can reach (`Joseph.Push.reachable/0`) is told of the logins of the batch it was there for (`Joseph.Auth.there_for?/2`: it logged in before by `login_seq`, and was not logged out before), in the order of `login_seq`, and the devices with the same ones share a notification. So a device logged out after the login is still told, since a login could otherwise keep the notice from the user's devices by logging them out first, and it is told nothing of a login that came after it was logged out.
The batch is planned and sent in a task, and other notifications do not wait for it. `Joseph.Push.tell/2` sends an entry once to the apps and the browsers in its `to` and returns those left: apps whose outbox could not be written, and browsers whose push service could not be reached or answered 429 or 5xx. The notifier tries those again after 2, 10 and 30 seconds and 2 minutes and then every 10 minutes, for a day, and the same when the task dies or cannot start.
The grace is also what lets the PushClaim hook of a browser that has just logged in again move its subscription to its new device before the notification goes, so that it is not told of itself.
When nobody is left, `Joseph.Auth.mark_alerted/1` sets `devices.alerted_at`. The application's notifier starts with `replay: true` and gathers the logins with no `alerted_at` (`Joseph.Auth.unalerted_logins/0`), however old, at the start and every hour, and again after 5 seconds when the database did not answer. So a restart at any point before the mark tells of the login again, and a device can get a notice twice; its tag, `login-<id of the first>`, puts the second in the place of the first. The migration that added the column marked the devices that were there, except those of the last hour, which the release before may have been about to tell of.
An Android app gets its part through its outbox, which hands nothing to a device that is logged out, and logging a device out deletes what its outbox held. So someone who logs in and then logs the phone out can keep the warning from it; the app then says itself that it was logged out (`Notices.loggedOut` in `Notices.kt`, see [android.md](android.md)).
Tests give the notifier `alert:` (called in the task with each entry's notification and `to`, and returning the `to` that is left), as they give it `deliver:`, and `alert_grace:`, `alert_interval:`, `alert_retries:` and `replay:`. They start `Joseph.Push.TaskSupervisor` themselves, and only a device with a subscription or an app is told.
`test/joseph/devices_alerted_migration_test.exs` runs the migration on a database of its own.
`priv/static/sw.js` and `manifest.webmanifest` make the app installable.
The manifest is linked by its plain address, because a fingerprinted one is not served.
The icon is a coat of many colours, drawn in `priv/static/icons/icon.svg` (with `icon-maskable.svg` and `badge.svg`); the PNG files beside them are renderings of those, so redraw them when an SVG changes.
Browsers only allow push over HTTPS or on localhost.

## The README's screenshots

The README's screenshots: `dev/screenshots/run.sh` retakes them from an isolated development server filled with made-up data, and `dev/screenshots/README.md` says how.
Retake them after a change to the pages they show.

## Nix

Nix: `flake.nix`, `nix/package.nix` (the release) and `nix/module.nix` (`services.joseph`).
`nix/tests/auto-compact-window.nix` is the flake check for `claude.autoCompactWindow` (`nix build .#checks.x86_64-linux.auto-compact-window`); the option reaches agents through the service environment and the `ExecStartPost` that copies it into the tmux server.
After changing dependencies, update the `hash` in `nix/package.nix`.
The flake only sees files git knows about.
