# Dictation

Speech to text in the message box: capture, Whisper, the correction pass and live text.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The user's and operator's guide is [dictation.md](../dictation.md).

## Dictation: `Joseph.Dictation`

### Capture and transcription (phase A)

`Joseph.Dictation`: speech to text in the message box, phase A of issue #70, documented with its hardware requirements in `docs/dictation.md`.
`config :joseph, :dictation` (`JOSEPH_WHISPER_URL` turns it on; `JOSEPH_LLM_URL`, `JOSEPH_DICTATION_CORRECTION`, `JOSEPH_DICTATION_CLAUDE`, `JOSEPH_DICTATION_MAX_SECONDS`; `services.joseph.dictation` in `nix/module.nix` sets them and adds `joseph-whisper.service` and `joseph-llm.service`, off by default).
The composer (`JosephWeb.ComposerComponents.composer/1`) draws a microphone (`<id>-mic` in `<id>-dictation`, owned by the `Dictation` hook in `assets/js/dictation.js`) when `Joseph.Dictation.enabled?/0`.
The hook asks its LiveView for a token (`dictation_token`, answered for every page by `JosephWeb.DictationHook`, five minutes, names the device) while the microphone opens, and starts recording without waiting for it: frames wait in `frames` until the channel joins, and what must follow the join (`stopping`, `stop`) waits in `afterJoin` (`whenJoined`). The ask goes through `requestToken` in `assets/js/token_request.js`, and the hook's `reconnected()` asks again: on a phone that has slept the first ask goes over a dead socket, and LiveView never answers a push made before a reconnect. The token and its checks are unchanged; only the asking is repeated, at most `MOST_ASKS` times, and no token within `TOKEN_MS` of the last ask fails the dictation. The hook captures with an AudioWorklet (`assets/js/capture_worklet.js`, a Blob URL, with the pure code in `assets/js/pcm.js`) and streams numbered 100 ms frames of 16 kHz PCM over `dictation:<id>` on `JosephWeb.UserSocket` (`assets/js/user_socket.js`, shared with the terminal).
`JosephWeb.DictationChannel` keeps them in memory, one dictation per device (`Joseph.Dictation.Registry`), with limits on length, frame size and rate, and on `stop` runs `Joseph.Dictation.transcribe/2`: silence is answered without Whisper, and otherwise `Joseph.Dictation.Whisper` posts a WAV to `/inference` with the prompt from `Joseph.Dictation.Vocabulary` (the task in view, `dictation/glossary.md` in the vault, the repositories, open tasks and Joseph's names; a task name that `Joseph.Secrets.secret?/2` finds a secret in is left out, of the prompt and of the correction's terms alike), through `Joseph.Dictation.GPU`, the one queue for GPU work.
It subscribes to the device's `Joseph.Auth.live_socket_id/1` topic before it checks the device, so a logout ends an open dictation with the error `unauthorised` and drops what was said. Like the terminal's channel it looks the device up again every 30 seconds (`config :joseph, JosephWeb.DictationChannel, recheck:`), in case the broadcast never came.
Tests stub the engines with `Req.Test` (`Joseph.Dictation.Engines`, `Joseph.DictationHelpers`); `test/joseph/dictation/live_test.exs` (tag `:whisper`) runs recordings against a real `whisper-server` when `JOSEPH_TEST_WHISPER_URL` is set.

### Correction (phase B)

Phase B is the correction pass (`Joseph.Dictation.Correction`): misheard forms from the glossary and `Joseph.Dictation.Learned` (`learned.md`, `rejected.md` in the vault's `dictation` folder), then `Joseph.Dictation.Matcher` (a port of the benchmark's matcher, with `Joseph.Dictation.Phonetic` following Python jellyfish's Rust build and the SCOWL list in `priv/dictation/common_words.txt`), then `Joseph.Dictation.Checker`, the yes or no of `llama-server` on the doubtful matches through the GPU queue.
The few recent messages its prompt holds come from the session the user dictates into (`context[:session_id]`), or Joseph's conversation when there is none.
Joseph's events are read from their masked copies (`Joseph.History.Masks.swap/1`), cut after masking, and a message with no current copy is left out.
A task's events have no copies, so its user inputs and progress notes are masked on the spot with `Joseph.Secrets.masked/1`, each whole before it is cut, since a JSON report cut short is no longer JSON and a value that is a secret only by its record would be missed.
`Joseph.Sessions.recent_events_of/3` filters the event types in the query, so other events cannot crowd the messages out.
The checker puts the transcript, candidates, glossary and messages in escaped double quotes.
`Correction.correct/2` returns `fallback` (`nil`, `"queue"`, `"model"` or `"dropped"`), which the channel sends in `corrections` and `hint/1` in `assets/js/dictation.js` shows for four seconds in the message box unless an error is showing; `report/3` sends the `[:joseph, :dictation, :correction]` telemetry event and a debug line, counts only.
`Vocabulary.workspace_glossary/1` reads `dictation/workspaces/<name>.md` and `Vocabulary.harvest/1` takes terms from the workspace's README, CLAUDE and AGENTS files (cached in `:persistent_term` by file and mtime); `terms/1`, `match_terms/1` and `aliases/1` take the context. `Vocabulary.glossary/0`, `workspace_glossary/1` and the learned aliases leave out an entry whose term or aliases hold a secret (`Joseph.Secrets.secret?/2`), as the task names are left out, since they all go to the speech and correction models.
`Joseph.Dictation.correction/0` is the backend in effect.
The channel pushes `final` with `correcting`, releases the device's registry entry, then pushes `corrections` (`at` in UTF-16 units).

### Holding the button on a phone, and the panel

A pointercancel during a hold is not a release (`assets/js/press.js`, tested in `assets/test/press.test.mjs`), so recording goes on until `touchend`, or a tap if that does not come.
On Android, Chromium cancels the touches of a window that loses focus (`GestureListenerManagerImpl.onWindowFocusChanged`), and an accessibility service that reads the clipboard takes the focus for a moment with a window of one pixel; after that the page gets no `touchend`.
The Android app's `PageView` holds a loss of focus back while a finger is down (`TouchFocus`), and after a cancel the page sends the app `watch-release` and the app answers `released` when the finger lifts (`watchRelease` in `assets/js/android.js`).
The page sends why it stopped and a trace of event names and times with `stopping`, which the channel logs as `Dictation stopped by the page`.
On a touch screen the button is 44 pixels and `<id>-dictation-panel` (`dictation_panel/1`, text from `assets/js/dictation_panel.js`) shows while it records: "Tap to stop" or "Release to stop", the time and the level, and is a stop button after a tap.
The hook replaces the raw words and draws chips in `<id>-corrections`; `assets/js/segment.js` follows the dictated words through the user's edits, and `dictation_learn` (`misheard` or `undone`) goes to `JosephWeb.DictationHook`.
A NaN answer makes the checker write `JOSEPH_LLM_RESTART_FILE`, which `joseph-llm-restart.path` watches (`Joseph.Dictation.request_restart/1`, at most once in two minutes for each engine).
Whisper's text is checked too (`Joseph.Dictation.Whisper.garbled/2`): what looks like a broken GPU's output is refused as `garbled` and `JOSEPH_WHISPER_RESTART_FILE` written, and a loop is refused without a restart.
`mix dictation.bench` runs the pass over benchmark cases.

### Push-to-talk from a key or an app button (#114)

`assets/js/ptt.js` holds one window listener in the capture phase for the key chosen in the settings (`joseph:ptt-key` in localStorage; off when there is none, with `suggestedKey` marked in the list: Right Option on a Mac, Right Control elsewhere, Volume down in the app). A right-hand modifier waits `MODIFIER_HOLD_MS` (250 ms) before it presses (`waits`); another key, a `pointerdown` or a `wheel` before then makes it a chord, which presses nothing, and so does another modifier already held when it goes down (by the event's flags, and for the same kind's left-hand key by the keydowns the page heard, since the flags cannot tell the sides apart; Windows' AltGr sets the Control flag and is let through), and the modifier's own events stay out of the page from its keydown to its keyup either way. Keys go by `keyName`, the key name, except the right-hand modifiers, which go by their `code` (`AltRight`, `MetaRight`, `ControlRight`) so that the left-hand ones stay free for shortcuts. `keysFor` gives the list a device is offered, so nothing else on the page, the terminal included, sees it.
Its pure parts are tested in node (`assets/test/ptt.test.mjs`): `chosenKey`, `usableKey`, `keyEvent` (press, release, wait, cancel, chord, swallow or pass, given where the hold stands, with the keyboard's repeats swallowed while the key is held and passed to the page when nothing is, as when its keydown went to the page behind a dialog) and `holdEdge` (start, take, stop or `stopWhenListening`, given the hook's state and which source holds it).
Each `Dictation` hook registers with `holdMounted` and leaves with `holdDestroyed`; a press goes to the hook whose box has the focus, or else the first one on screen, and its release to the same hook whatever has the focus by then.
The hook's `holdDown(source)` and `holdUp(source)` run `holdEdge` and use the same `start()`, `stop()` and `stopWhenListening` as a held microphone, with `mode` set to `hold`; `this.holder` is the source holding it and is cleared at `idle` and `error`.
The window's `blur` and the page becoming hidden release the key.
While a right-hand modifier is held for push-to-talk, `heldFlag` names the flag it sets on other keys (`ctrlKey` for Right Control), and the `Composer` hook in `assets/js/hooks.js` leaves that flag out when it reads Enter: Enter is then a plain Enter, and Shift+Enter a new line, which the hook types itself since the browser types none with Control down. The modifier pressed with Enter at once is still a chord (Ctrl+Enter), and sends.
The settings section `#push-to-talk` in `JosephWeb.SettingsComponent` (drawn only when dictation is on, `phx-update="ignore"`) is filled by the `PushToTalkSetting` hook: `#push-to-talk-key`, `#push-to-talk-other` (the next usable key pressed, through `captureKey`) and `#push-to-talk-state`.
The app's keys are offered and used only when `appCatchesKeys` finds JosephAndroid 0.3.0 or later in the browser's name for itself: earlier versions have the same name and catch nothing.
A choice that cannot be stored is kept in memory for the page, and the stored one is removed, so a reload finds push-to-talk off rather than the key before.
Losing the window's focus, or the page being hidden, lets go of the key and of `app-key` too (the notification shade takes the focus without pausing the app); a Flic button is not let go, since its own release still comes over Bluetooth.
A keyup of a key that went down while a message box was there is still taken after the last box has gone, so that the next press is not taken for a repeat.
In the Android app the page tells the app which of `APP_KEYS` to catch (`ptt-key`, null while no message box is on the page) and takes `ptt` messages from the app as presses and releases from `app-<source>` (`appSource`). `appPress` decides whether a press counts; a press of the app's key names it (`key`, from app 0.3.1) and counts only while that key is the one chosen; the app's side is in [android.md](android.md).
`assets/test/ptt_dom.test.mjs` checks it in Chromium with real key events sent through the DevTools protocol, since Playwright's keyboard has no F13, and with a stand-in for the app's end of `window.JosephAndroid`; it needs playwright-core in `dev/screenshots/node_modules` and is skipped without it.
Not checked on a device: a keyboard-only button on a phone, and whether a press relayed from the app starts the `AudioContext` with no touch on the page ([push-to-talk-plan.md](../push-to-talk-plan.md)).

### The phone's assistant gesture (#52)

`assets/js/assist.js` takes the Android app's `assist` message (its header lists the messages) and calls `assist()` on the `Dictation` hook of the box that has `data-assist`, which only the dashboard's composer has (the `joseph` attr of `JosephWeb.ComposerComponents.composer/1`).
It listens from the moment the module loads, since the app sends `assist` after the page's first hello, before any box may be drawn; `assistStep` waits on `/` and the login pages and goes to `/` from any other page.
`assist()` starts a dictation with `mode` set to `assist` and a `pauseWatch()` from `assets/js/pause.js`, which `captured` feeds each frame's level and length: 300 ms of speech and then 1.5 s of quiet stop it with the reason `pause`, 8 s with no speech cancels it as "Nothing was heard", and at 30 s it stops whatever is heard (`assist_limit`), its words kept in the box and not sent (`afterText`'s `long`) (`PAUSE`).
The time is counted in audio, not on the clock, so a late frame makes no pause.
A frame is loud when its level is at least `speaking` (0.1) and three times the room's (`aboveRoom`); the room's level falls at once to a quieter frame and rises over a second (`riseMs`) to a louder one that is not speech. Loud frames count as speech only in a run of 200 ms (`runMs`), and a shorter run is part of the quiet. With one fixed level, a quiet room on the Pixel kept a dictation open for 14.2 s, every stray frame starting the quiet over.
`heard()` also says how much of the speech was clear (level 0.3 or more); under 400 ms of it is `faint`. `afterText` keeps faint words, and words that are only a phrase Whisper makes up from noise (`madeUp`, such as "Thank you." or "I have a question."), in the box unsent as `unsure`, which the app's cover shows with **Unlock and send**. The hook puts what the watch heard in its trace (`noteHeard`).
At the final text `assistFinished` decides (`afterText`): the words are sent if the box was empty when the gesture came and holds only them at the end, with no files attached (the form's `data-has-attachments`); they are added to the draft otherwise, and nothing happens with no words.
A gesture not taken within `ASSIST_WAIT_MS` is dropped, and a new one clears an unlock or a countdown an earlier one left.
It clears the words too, if a gesture left them in the box and the user has not touched them since (`leftFromGesture`), so that a request that was refused or stopped does not make the next one a draft. Those words are remembered in `localStorage` (`joseph:assist-left`), since the box's text comes back after a reload. Anything typed in the box makes its text the user's (`boxTouched`), and that is never cleared; nor are words with files waiting.
To send, the page asks the app to `unlock`: `unlocked` runs the countdown in `<id>-assist` (`assist_countdown/1`, `SEND_AFTER` seconds), which shows all the words, whether the user has just unlocked the phone or it was open. Before 24 December 2026 an unlock sent them at once. `#message-assist-cancel`, a pointer on the box, a key or the user's own typing stops the countdown, and so do the page going out of sight, the app's `screen-off` and a `joseph:dictation` `starting`. At nought `send` checks again, and keeps the words if the page is hidden, the hook is not idle or files are attached.
`unlock-failed`, or the screen going off before the unlock, keeps the words in the box (`notUnlocked`) until the app's **Unlock and send**. If the screen goes off while the user is still speaking (`screenWentOff`), the page asks for no unlock when the words are ready, and keeps them in the same way.
In a browser there is no app, so the countdown runs at once; nothing but the app sends `assist`, though.
The hook says how it stands with `assist-state`, which the app's screen over the lock screen shows ([android.md](android.md)); `listening` and `transcribing` carry the gesture's live words (`interim`), and a draft's text is never put in one.
`setState` also sends the window event `joseph:dictation`, which `assets/js/read_aloud.js` listens to.
`assets/test/assist.test.mjs`, `pause.test.mjs` and `token_request.test.mjs` test the pure parts in node, `read_aloud_dom.test.mjs` the countdown in Chromium with a stand-in for the app, `assist_dom.test.mjs` the live words and the words an earlier gesture left, with the hook itself, and `dictation_dom.test.mjs` the hook itself in Chromium with its fake microphone and a stand-in channel: the token asked again after a reconnect, and frames recorded before the join.
The settings section `#settings-assistant` (drawn only when dictation is on, shown only in the app from 0.4.1) is filled by the `AssistantSetting` hook.

Checked on the Pixel 8 Pro (LineageOS 24, Android 17) on 17 December 2026, with a `.dev` build against an isolated development server running a Joseph: with the phone unlocked, a long press of the power button set to "Digital assistant" started `ACTION_ASSIST` from `com.android.systemui`, and both tries dictated, sent after the countdown and had the reply read by TextToSpeech. No key event reached `dispatchKeyEvent` (`adb logcat -s JosephAssist`), so the button's release is not delivered and the pause or a tap ends the dictation. Talk nearby can keep a dictation going: the second try ran on for about 19 s and took in words that were not meant for Joseph, which is why `longestMs` was added. The lock-screen cover and sending after an unlock were not tried.

Garth's trial on the same phone later in December tried them: Android's prompt covered the cover's buttons, and the words went the moment the phone unlocked. The changes were run on an emulator (Android 17, a PIN) on 24 December 2026, in light and dark: unlocking counted down and sent, and nothing went after **Don't send**, after backing out, after the screen went off under the prompt or while speaking, or on a later unlock made some other way. The emulator has no fingerprint sensor under its screen, so the words under that prompt are still to be looked at on the phone.

### Reading replies aloud (#52)

`assets/js/read_aloud.js` reads Joseph's new replies when the device's setting is on (`joseph:read-aloud` in localStorage, off when absent); its header has the rules and the app's messages.
The `ReadAloud` hook is on `#read-aloud`, which `JosephWeb.ComposerComponents.read_aloud/1` draws above the dashboard's box, and watches `#messages` with a `MutationObserver`.
A message counts as new when its `messages-<seq>` number is above every one seen so far (`newMessages`, `highestOf`), so a stream reset, a change of topic and the earlier messages loaded read nothing; a change of `data-filter` raises the mark and stops the speaker, with what waited.
Only Joseph's messages (`:not([data-own])`) are read, from their `.markdown`, through `speechOf` in `assets/js/speech_text.js`, which leaves out `pre`, pictures, addresses (bare ones with a path or a query too) and key-like runs of letters and digits, and cuts the text into pieces of at most `CHUNK` characters at sentence ends.
`engine/1` answers `app` from JosephAndroid 0.4.1 (`APP_SPEECH_SINCE`), which reads through `speak` messages, `browser` where `speechSynthesis` exists, with a voice from `pickVoice`, and null otherwise.
The speaker reaches a voice only through `voices` (`kind`, `speak(item)`, `stop()`), and `voiceFor/1` picks the one for the device from `engine/1`.
The `speaker` queue keeps at most `QUEUE` messages, holds while the microphone is open (the `joseph:dictation` event's `starting` and `listening`) and stops on `#read-aloud-stop`, Escape and the hook's `destroyed`.
The settings section `#settings-read-aloud` is filled by the `ReadAloudSetting` hook: `#settings-read-aloud-on`, `#settings-read-aloud-try` and `#settings-read-aloud-state`, which names the engine and voice.
`assets/test/read_aloud.test.mjs` and `speech_text.test.mjs` test the pure parts and the voice interface in node, `read_aloud_dom.test.mjs` the hooks in Chromium with a fake `speechSynthesis` and a stand-in for the app, and `test/joseph_web/live/read_aloud_test.exs` the markup.

#### Where speech made on the server plugs in

Garth chose, on 17 December 2026, to make the speech on the server later, with Piper or Kokoro as a service, so that every device has the same voice and no text leaves his machines. It is a task of its own after #52, with a NixOS service. Today the app's voice is the phone's default engine (Speech Recognition and Synthesis from Google on the Pixel, voice `en-GB-language`), which may send the text to Google, and a browser's voice may too.
What it needs:

- A speech service on loopback, run by the NixOS module as `joseph-whisper` is, with its address in a `JOSEPH_*` variable read in `config/runtime.exs`, and a route or channel of the server's that turns a piece of text into audio for a logged-in device. The pieces are the ones `speechOf` already makes.
- A third entry in `voices` in `read_aloud.js`, such as `server`, whose `speak(item)` fetches each piece's audio and plays it in order, calling `speaker.ended(item.id)` at the end or on a failure, and whose `stop()` stops playback. `engine/1` answers `server` when the server says it can speak, before `app` and `browser`.
- In the app, audio played by the page stops with the screen off, which the phone's TextToSpeech does not. The server's voice would need a message such as `play {id, urls}` for the app to play the audio itself (`Speech.kt`, with the same audio focus), answered with `speech` as now.
- The settings line (`describe/3`) names the server's voice.

Nothing else in the speaker, the hooks or the settings has to change.

### Live text (phase C, part one)

Live text (phase C, part one): with `:interim_url` (`JOSEPH_WHISPER_INTERIM_URL`, `joseph-whisper-interim.service` with base.en), the channel runs a live pass each `:interim_every` ms of new audio (`JOSEPH_DICTATION_INTERIM_EVERY`, 1000 by default; `JOSEPH_DICTATION_INTERIM=0` turns live text off) (`Joseph.Dictation.interim/2`, `:interim` in the GPU queue, dropped while it is busy) and pushes `interim` (`seq`, `stable`, `tentative`) from `Joseph.Dictation.Interim`, which settles words by LocalAgreement-2, aligning them by text and using Whisper's times only to cut the window.
The page says `stopping` when the user stops, a pass running at `stop` is killed, and no `interim` comes after `final`.
The hook shows it in `<id>-dictation-live` (`assets/js/live_text.js`), never in the box.
Live passes must not go to the final pass's `whisper-server`, which finishes a pass whose caller has gone.
`test/joseph/dictation/live_interim_test.exs` (tag `:whisper`) measures it on real engines.
Not built: resuming after a dropped connection and auto-stop on silence (the rest of phase C), and the opt-in Claude pass.
