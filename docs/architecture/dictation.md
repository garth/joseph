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
The channel pushes `final` with `correcting` (and, for the assistant gesture's dictation on a phone that can prove an unlock, a `proof` nonce: [android.md](android.md#proof-of-unlock-josephphoneunlock)), releases the device's registry entry, then pushes `corrections` (`at` in UTF-16 units).

### Holding the button on a phone, and the panel

A pointercancel during a hold is not a release (`assets/js/press.js`, tested in `assets/test/press.test.mjs`), so recording goes on until `touchend`, or a tap if that does not come.
On Android, Chromium cancels the touches of a window that loses focus (`GestureListenerManagerImpl.onWindowFocusChanged`), and an accessibility service that reads the clipboard takes the focus for a moment with a window of one pixel; after that the page gets no `touchend`.
The Android app's `PageView` holds a loss of focus back while a finger is down (`TouchFocus`), and after a cancel the page sends the app `watch-release` and the app answers `released` when the finger lifts (`watchRelease` in `assets/js/android.js`).
The page sends why it stopped and a trace of event names and times with `stopping`, which the channel logs as `Dictation stopped by the page`.
On a touch screen the button is 44 pixels and `<id>-dictation-panel` (`dictation_panel/1`, text from `assets/js/dictation_panel.js`) shows while it records: "Tap to stop" or "Release to stop", the time and the level, and is a stop button after a tap.
The hook replaces the raw words and draws chips in `<id>-corrections`; `assets/js/segment.js` follows the dictated words through the user's edits, and `dictation_learn` (`misheard` or `undone`) goes to `JosephWeb.DictationHook`.
A NaN answer makes the checker write `JOSEPH_LLM_RESTART_FILE`, which `joseph-llm-restart.path` watches (`Joseph.Dictation.request_restart/1`, at most once in two minutes for each engine).
Whisper's text is checked too (`Joseph.Dictation.Whisper.garbled/2`): when it looks like a broken GPU's output, `transcribe/2` sends the same audio once more, inside the same turn in the GPU queue. If the second text is broken too, it is refused as `garbled` and `JOSEPH_WHISPER_RESTART_FILE` is written. A loop is refused at once, without a restart.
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
To send, the page asks the app to `unlock`: `unlocked` runs the countdown in `<id>-assist` (`assist_countdown/1`, `SEND_AFTER` seconds), which shows all the words and the bar of a file's upload (`progress_bar/1`), which fills up, whether the user has just unlocked the phone or it was open. Before 24 December 2026 an unlock sent them at once. The box floats at the end of the conversation as the Working line does ([web-ui.md](web-ui.md)). The three seconds start with the first frame that shows it, and the bar and the timer start together (`fill`); a page that draws no frame in that time keeps the words. A screen reader is told once, through the hook's status line, that the words go in three seconds and how to stop them. `#message-assist-cancel`, a pointer on the box, a key or the user's own typing stops the countdown, and so do the page going out of sight, the app's `screen-off` and a `joseph:dictation` `starting`. At nought `send` checks again, and keeps the words if the page is hidden, the hook is not idle or files are attached. Once the words are sent the box can no longer be pressed, and it leaves when the message comes into the list, so that one makes way for the other in one movement, or after `GIVE_WAY_MS` if none comes (`giveWay`).
`unlock-failed` keeps the words in the box (`notUnlocked`) until the app's **Unlock and send**. The screen going off means stop, whether the user is speaking, the words are being written down, the unlock is asked for or was backed out of, or the countdown runs (`giveUp`; `screenWentOff` while there are no words yet): the words stay in the box, the page reports `idle`, so the app takes its cover away, and no unlock sends them, since nothing on the lock screen asks for one any more. Until 26 December 2026 the cover stayed with **Unlock and send** on it, and the way back into the phone led through that button. The page cannot tell the power button from the screen's own timeout, so both stop the send.
Every send of the gesture's goes out with a mark in the form's hidden field, and where the server gave a nonce with the words, `send` first has the app sign it, which Android allows only on an unlocked phone ([android.md](android.md#proof-of-unlock-josephphoneunlock)).
In a browser there is no app, so the countdown runs at once; nothing but the app sends `assist`, though.
The hook says how it stands with `assist-state`, which the app's screen over the lock screen shows ([android.md](android.md)); `listening` and `transcribing` carry the gesture's live words (`interim`), and a draft's text is never put in one.
Over the lock the words may first be put to the quick lane, below.
`setState` also sends the window event `joseph:dictation`, which `assets/js/read_aloud.js` listens to.
`assets/test/assist.test.mjs`, `pause.test.mjs` and `token_request.test.mjs` test the pure parts in node, `read_aloud_dom.test.mjs` the countdown in Chromium with a stand-in for the app, `unlock_dom.test.mjs` the proof of unlock in the same way, `assist_dom.test.mjs` the live words and the words an earlier gesture left, with the hook itself, and `dictation_dom.test.mjs` the hook itself in Chromium with its fake microphone and a stand-in channel: the token asked again after a reconnect, and frames recorded before the join.
The settings section `#settings-assistant` (drawn only when dictation is on, shown only in the app from 0.4.1) is filled by the `AssistantSetting` hook.

Checked on the Pixel 8 Pro (LineageOS 24, Android 17) on 17 December 2026, with a `.dev` build against an isolated development server running a Joseph: with the phone unlocked, a long press of the power button set to "Digital assistant" started `ACTION_ASSIST` from `com.android.systemui`, and both tries dictated, sent after the countdown and had the reply read by TextToSpeech. No key event reached `dispatchKeyEvent` (`adb logcat -s JosephAssist`), so the button's release is not delivered and the pause or a tap ends the dictation. Talk nearby can keep a dictation going: the second try ran on for about 19 s and took in words that were not meant for Joseph, which is why `longestMs` was added. The lock-screen cover and sending after an unlock were not tried.

Garth's trial on the same phone later in December tried them: Android's prompt covered the cover's buttons, and the words went the moment the phone unlocked. The changes were run on an emulator (Android 17, a PIN) on 24 December 2026, in light and dark: unlocking counted down and sent, and nothing went after **Don't send**, after backing out, after the screen went off under the prompt or while speaking, or on a later unlock made some other way. The emulator has no fingerprint sensor under its screen, so the words under that prompt are still to be looked at on the phone.

### The end of speech

`Joseph.Dictation.Turn` judges a pause in a dictation that a pause ends, and `nix/voice/joseph_voice.py` (the unit `joseph-voice`) runs the model.
`pauseWatch(options, on)` calls `on.quiet(ms)` once in each pause, when the quiet after speech reaches `askMs` (300), and `on.speech()` when speech begins again after it; `setQuiet(ms)` sets how long that one pause must last, within `leastQuietMs` and `mostQuietMs`, and answers false when there is no such pause. A loud frame that may be the start of speech asks nothing.
The hook's `askTurn` pushes `quiet` with a `seq` of its own and the quiet's length when the join's reply had `turn: true`, `spokeAgain` pushes `speech`, and `turned` applies a `turn` only for the latest `seq`, with a verdict it knows, while listening.
The channel takes off all but 60 ms of the quiet (a second at most, whatever the page says), sends the last eight seconds before it to `Turn.probability/1` in a task under dictation's task supervisor, and never waits for it: a newer `quiet`, `speech`, `stopping` or the end kills the task. It skips the GPU queue, since the model runs on the CPU.
`Turn.verdict/2` is `:finished` at `:turn_finished` (0.8), `:unfinished` at `:turn_unfinished` (0.3) or at a veto, and `:unsure` between or with no answer in `:turn_timeout` (400 ms); `Turn.wait_ms/1` gives `:turn_short_ms` (600), `:turn_long_ms` (3000) and `nil`, which leaves the page's own 1.5 s.
`Turn.veto?/1` reads the live text (settled and tentative) and can only make the verdict `:unfinished`. Nothing in the text can bring an end nearer.
It is true for a last word from the joining list, for a trailing comma or dash, and for a last sentence that wants another word: a verb that takes an object after "to", "can you" or the like, a preposition in a command, or a subject after "that" or "if". Questions and sentences that are whole with the same last word are left out by their first words.
The text has to have heard the last words for that. When `quiet` comes and it has not, a live pass starts at once, without waiting for a second of new audio, and the model's answer is kept (`unjudged`) until that pass is done, 800 ms have gone by, or the pass is refused by a busy queue. Older text is never used to judge while a pass is running.
`Turn.mode/0` is `"off"` without `:turn_url`, and else `"shadow"` unless `:turn` is `"on"`. In shadow the page still asks, so that there is something to log, and is sent no `turn`.
`Turn.log/2` writes one line for each verdict when the next thing happens (`resumed`, or `ended` with `pause`, `limit`, `stopped`, `cancel`, `superseded` or `closed`), with numbers and those words only.
The page may ask twice for each second of the longest dictation and no more.
`test/support/fixtures/turn_phrases_unseen.txt` has the 240 phrases the word rule was measured on, written by somebody who had not seen it. Keep it unseen: write a new set to tune the rule on.
The quiet is taken off because Smart Turn was trained on speech that ends at its last word: with 300 ms of silence left on, 10.8 % of 260 unfinished test clips scored 0.8 or more, against 6.2 % without.
`test/joseph/dictation/turn_test.exs` and `test/joseph_web/channels/dictation_turn_test.exs` test the server side with a stand-in for the model, `assets/test/pause.test.mjs` the watch, and `assets/test/turn_dom.test.mjs` the hook in Chromium. `joseph_voice.py --self-test` checks the features against values from transformers' `WhisperFeatureExtractor`, and the flake check `voice` (`nix/tests/voice.nix`) runs the service with the real model.

### Quick answers at the lock screen: `Joseph.QuickAnswers`

`Joseph.QuickAnswers.answer/2` takes the words of one dictation and gives `{:quick, kind, answer}` or `{:unlock, reason}`; its moduledoc has the order of the steps and the settings (`config :joseph, :quick_answers`, from the `JOSEPH_QUICK_*` variables).
The security boundary is what the lane's code calls, and no prompt is part of it: the lane's modules call no session, read no event, input, file or vault path and write nothing.
What it reads of the server is `Joseph.QuickAnswers.Names.list/0`, used only to refuse (so it takes the glossary from `Vocabulary.known/0`, which keeps the entries that `glossary/0` leaves out for holding a secret), and `Joseph.Schedules.Zone.of_user/0` for the clock.
Keep it so: a new step that reads anything of the user's, or gives a model a tool, takes the boundary away, and `test/joseph/quick_answers_test.exs` has the tests that hold it (no event, input or draft written, nothing of the server's names in a prompt, injections in the request and in a model's reply); `test/joseph/quick_answers/weather_test.exs` has the weather service's reply.
`Joseph.QuickAnswers.Phrase.plain/1` makes a request plain for the parsers and the word list, and `spelled/1` is the same without taking the polite words off the ends. `Joseph.QuickAnswers.Names.plain/1` spells the server's names with it, so that "Zeb's ledger" and "C++ port" are found in a request; `Words.names?/2` compares both with and without apostrophes.
`Joseph.QuickAnswers.Compute.answer/3` answers only a request it parses whole, so its answer is a function of the request and the clock.
`Joseph.QuickAnswers.Limiter.allow?/0` counts everything after that, word-list refusals too, since a refusal tells a guesser whether a word is one of the server's names; `reset/0` is for tests.
`Joseph.QuickAnswers.Weather.asks/2` says what a weather question is about: where the phone is, the configured place, a town on the list, something private or a name that is not on it. The last two wait for the unlock (`:private_place` and `:no_such_place` in the log). `answer/3` builds its sentence from numbers it has checked against a range, and `query/1` is the whole of what the forecast service is sent.
Only the first kind asks the phone (`Joseph.Phone.Location.nearby/2`, [android.md](android.md)), and that forecast is not cached.
`Joseph.QuickAnswers.Places.find/3` finds the town in `priv/towns/towns.txt`, whose moduledoc has the rules for names that people and streets have too. It makes no request. `fold/1` is how a name is spelt in the file, and `dev/towns/convert.py` has the same rules in Python; `places_test.exs` checks that they agree over the whole file.
The list is made with `dev/towns/update.sh`, which downloads the sources, or takes them from the folder it is given. GeoNames changes its files daily, so the result is committed, with the sources' SHA-256 in `priv/towns/COPYRIGHT`. It is 3.3 MB, 1.4 MB compressed, and is searched as one binary.
No outside text is in an answer about the weather: the town's name and country come from the list.
`Joseph.QuickAnswers.Fetch.json/1` makes every request to an outside service and the classifier's to the local model: once, with no redirect followed, uncompressed, and with a reply over 256 kB dropped.
The time limits add up to less than the `:wait` of nine seconds: three for the phone and four for the forecast.
`Joseph.QuickAnswers.Words.refusal/2` is the first vote, in code, and it errs towards refusing; the list of 125 labelled requests in `test/support/fixtures/quick_requests.txt` says what it must refuse and should pass.
`Joseph.QuickAnswers.Classifier.classify/1` is the second: the local model through the GPU queue as `:quick`, for which correction checks that wait or run are dropped, asked for one token with its probabilities, and `probability/1` wants "yes" to have `:threshold` (0.975) of the weight of "yes" and "no" together.
A busy queue, a timeout, a model that is down or an answer that is neither word is an unlock.
`Joseph.QuickAnswers.second_reading/1` gives "What's the …?" for a request that starts "was the", "that's the" or "the". It is tried once, only after `:not_a_question` or `:unsure`, through the same code, word list and classifier, and it counts as one request with the limiter. The model that answers is then sent the second reading.
`dev/quick/measure.exs` measures the threshold on `quick_requests.txt`, `quick_bar.txt` and `quick_bar_unseen.txt` in `test/support/fixtures`. The word list was tightened from the second and must not be from the third, which shows how it does on requests it has not met.
`Joseph.QuickAnswers.Model.answer/1` asks the local model or Anthropic's Messages API (`local_body/1`, `anthropic_body/2`), with one instruction (`system/0`) and the request as shown (control characters out, 400 characters at most).
The model's fixed sentence for declining (`declined/0`), an empty answer, one cut short by the token limit and a refusal are unlocks, and `clean/1` cuts what is shown and read to 320 characters.
The API key is read from `:key_file` at each call, and the addresses of both outside services, Open-Meteo and Anthropic, are fixed in the code, so no setting can send the key or the place elsewhere.
An exception anywhere in `answer/2` is `{:unlock, :error}`, and its log line has the lane, the kind or reason and the milliseconds.

The channel answers a `quick` push from `socket.assigns.final`, the text it transcribed and pushed as `final`, and takes no text from the page.
It answers once for each dictation, in a task under dictation's task supervisor, and replies `%{lane: "quick", kind, answer}` or `%{lane: "unlock"}` with no reason; after `:wait` (9 s), or when the task dies, it replies with the unlock and kills the task.
The lane sorts the final text as Whisper gave it and does not wait for the correction pass. Before a request goes to a model, or the weather of a town is asked for, `Joseph.Dictation.Correction.likely/2` puts in every name it may have meant, the doubtful ones too, and one of the server's names in that reading is an unlock. A harmless word that sounds like such a name is refused with it.
The join's reply has `quick: true` when the lane is on.

On the page, the app's `assist` message carries `locked`, and `assistFinished` in `assets/js/assist.js` is given a `quick` function by the hook only when the gesture came over the lock, the join said `quick`, there are words and the app is at least `APP_QUICK_SINCE` (0.5.0), since an older app takes a state it does not know as the end and goes back to the lock screen (`CLOSE` in `Assist.kt`).
`askQuick` reports `asking`, pushes `quick` with an empty payload and `QUICK_WAIT_MS`, and on `{lane: "quick", answer}` reports `answer`, with `play: true` when read-aloud is on and the server's voice reads (the page then sends the speech) or `speak: true` when the phone's own does; any other reply, an error or a timeout goes to `toUnlock`, the path every locked request took before.
A reply that comes after the user unlocked, discarded or made a new gesture is dropped.
The words stay in the box while the answer shows, so that **Ask Joseph** can send them: `discard`, the app's `screen-off` and a new gesture clear them (`forget`). A `screen-off` that comes while the server still decides keeps the words unsent and drops the answer. When an answer reaches the app after the cover has gone, the app looks at the keyguard and says `unlocked` (`open`) or, if the phone has locked again, `unlock-failed` with `answer: true`, which keeps the words too (`open` in `UnlockProof.kt`). An `unlock-failed` without it, from a PIN cancelled after **Ask Joseph**, changes nothing while an answer shows: it stays on the cover, and its question is still forgotten at the next gesture.
A second gesture while the first still listens does not start another dictation: `assist()` takes the new `locked` and reports the state again with the words so far, so that the new cover shows them.
The hook keeps the dictation's channel open until the answer or the corrections have come, whichever is later (`asking` in `assets/js/dictation.js`).
`test/joseph/quick_answers/` tests each module, `test/joseph_web/channels/dictation_quick_test.exs` the channel, `assets/test/quick_dom.test.mjs` the hook in Chromium with stand-ins for the app and the channel, and the flake check `quick` (`nix/tests/quick.nix`) the module's options.
`dev/quick/measure.exs` runs the labelled requests through the word list and the local model, for the figures in [dictation.md](../dictation.md#quick-answers-at-the-lock-screen).

### Reading replies aloud (#52)

`assets/js/read_aloud.js` reads Joseph's new replies when the device's setting is on (`joseph:read-aloud` in localStorage, off when absent); its header has the rules and the app's messages.
The `ReadAloud` hook is on `#read-aloud`, which `JosephWeb.ComposerComponents.read_aloud/1` draws above the dashboard's box, and watches `#messages` with a `MutationObserver`.
A message counts as new when its `messages-<seq>` number is above every one seen so far (`newMessages`, `highestOf`), so a stream reset, a change of topic and the earlier messages loaded read nothing; a change of `data-filter` raises the mark and stops the speaker, with what waited.
Only Joseph's messages (`:not([data-own])`) are read, from their `.markdown`, through `speechOf` in `assets/js/speech_text.js`, which leaves out `pre`, pictures, addresses (bare ones with a path or a query too, of any scheme) and commit hashes, and cuts the text into pieces of at most `CHUNK` characters at sentence ends.
`withoutKeys` there puts `UNREAD` ("a key, not read out") in the place of a credential: the shapes in `MARKED` (private keys, JSON Web Tokens, and the prefixes of common services' keys), and any other long run that `jumbled` takes for one. Ordinary numbers, words, file names and versions are read. It is a guess made from the shape, beside the server's own masking and not in place of it.
`engine/2` says which voice reads: `server` when the page's head has `meta[name=joseph-speech]` (`Joseph.Speech.available?/0`) and the device can play it (JosephAndroid 0.6.0, `APP_PLAY_SINCE`, or a browser with Web Audio), and otherwise null, or the device's own voice if `joseph:read-aloud-device-voice` is `on` in localStorage (off when absent).
The device's own voice (`deviceEngine/1`) is `app` from JosephAndroid 0.4.1 (`APP_SPEECH_SINCE`), which reads through `speak` messages, or `browser` where `speechSynthesis` exists, with a voice from `pickVoice`.
The speaker reaches a voice only through `voices` (`kind`, `speak(item)`, `stop()`), and `voiceFor/1` picks the one for the device from `engine/2`.
With no voice to read, `whyNot/2` gives the reason and the page says it once.
`noticeText/2` has the words of every notice, which the `ReadAloud` hook shows in `#read-aloud-notice` for `NOTICE_MS` or until a reading begins.
Each tab that shows the conversation sees a new reply, so a tab claims it first (`claim` in `assets/js/one_tab.js`), with a Web Lock named after its number and words that it then holds.
A tab that is reading claims at once, one in sight after `IN_SIGHT_MS` and one out of sight after `OUT_OF_SIGHT_MS`; Web Locks need HTTPS or localhost, and without them, and in the app, nothing is shared.
The `speaker` queue keeps at most `QUEUE` messages, holds while the microphone is open (the `joseph:dictation` event's `starting` and `listening`) and stops on `#read-aloud-stop`, Escape and the hook's `destroyed`.
The settings section `#settings-read-aloud` is filled by the `ReadAloudSetting` hook: `#settings-read-aloud-on`, `#settings-read-aloud-device` (the fallback), `#settings-read-aloud-try` and `#settings-read-aloud-state`, which names the voice.
`assets/test/read_aloud.test.mjs` and `speech_text.test.mjs` test the pure parts and the voice interface in node, `read_aloud_dom.test.mjs` the hooks in Chromium with a fake `speechSynthesis` and a stand-in for the app, and `test/joseph_web/live/read_aloud_test.exs` the markup.

#### The server's voice

`joseph-speech` (`nix/speech/joseph_speech.py`, `services.joseph.speech`) runs Piper on the CPU behind `POST /speak?voice=NAME` on loopback: the text is the body and the answer a WAV file, 16-bit mono at the voice's own rate (22,050 Hz for the default).
It loads every voice at the start and speaks a word with each, so the first request is not slower than the rest.
Piper pads each sentence with 110 to 260 ms of quiet at both ends, so `trimmed` cuts that to 40 ms before and 60 ms after, and 0.35 s of quiet is put after each sentence.
Piper makes each sentence as loud as its loudest sample allows, which left them between -14 and -23 LUFS. `levelled` brings each to the same loudness, about -16 LUFS, and turns down the few milliseconds around a peak that would then be too loud.
Text is escaped so that `[[ ]]`, which Piper reads as phonemes, is read as text.
It is a program of its own because Piper is under the GPL, version 3 or later; the script carries that licence, with its text in `nix/speech/COPYING`, and nothing of the server may be imported into it.

Piper makes the sound of a sentence in one go, onnxruntime keeps the memory that takes, and what drives it is the number of sounds and not of letters: a digit or a Chinese character can be ten sounds or more.
So `parts` splits a sentence into runs of at most `SOUNDS_AT_ONCE` sounds, at a pause where there is one, and a request of more than `MOST_SOUNDS` sounds or `MOST_BYTES` of sound is refused with 413.
The sizes agree along the way: `MOST_BYTES` is under `Joseph.Speech.most_bytes/0`, which in Base64 is `LONGEST_PIECE` in `Player.kt`.
espeak-ng is not safe to use from two threads, so `ESPEAK` guards it, and the model is behind a lock of its own.
A request has `ARRIVE_SECONDS` to arrive and `ANSWER_SECONDS` to be answered; one that spent more than half of that waiting for others gets 503 `busy`, and one whose caller has gone is given up.
The unit has less than the dictation engines have: no cache, no view of other processes, IPv4 only, no memory that is both written and run, and only the system calls of an ordinary service. The flake check starts the unit itself in a virtual machine and has it speak.
Any program on the machine can reach the port, as with `joseph-voice`, and one that keeps connecting can hold others up; an agent gains nothing by it that running as the server's user does not give it.

`Joseph.Speech.speak/2` asks it, through `Joseph.Speech.Limiter`: 4 pieces at once for the server, 2 for a device, and 120 pieces and 30,000 characters a minute for a device.
`JosephWeb.SpeechController` serves `POST /speech` to a logged-in device, with the CSRF token in `x-csrf-token` and `{"text": ...}` of at most 1,000 characters.
The answer is `audio/wav` with `cache-control: private, no-store`, or JSON with an `error`: `empty` (400), `too_long` (413), `busy` (429), `off` or `failed` (503).
The route is left out of the request log, since its parameters are the words of the conversation, and only the kind of a failure is logged.
The endpoint reads out text the page sends, so it tells a device nothing it does not have already.
`Joseph.Speech.choose/1` keeps the voice chosen in `#settings-voice` (drawn when more than one is installed) as the preference `speech.voice`, one for the whole server; a chosen voice that is no longer installed gives way to the configured one.

`assets/js/server_voice.js` plays it.
`piecesOf` breaks the first chunk of `speechOf` into a first piece of about a sentence, which is quick to make, a second of at most `SECOND_AT_MOST` characters and the rest.
`serverReader` asks for the first piece alone, then for two at a time and at most `LOOK_AHEAD` beyond the one being heard, so a long reply that is stopped has not all been made; a hidden page asks for all of them, since Android may stop it.
A failure is tried again after `RETRIES`, and a busy answer after `BUSY_RETRIES`, up to ten seconds, because the pieces of a reading that was just stopped may still be being made.
A piece that cannot be made ends the reading after the ones before it, with a notice (`long` when the service answers 413), and with the fallback on the device's own voice reads the rest.
`browserPlayer` schedules the pieces in one `AudioContext`, one after the other with no gap.
Browsers keep that context suspended until the user touches the page, so a tap or a key resumes it while read-aloud is on, a reading held back says so after `BLOCKED_MS` and is given up after `GIVE_UP_MS`.
On an iPhone it sets `navigator.audioSession.type` to `playback` while it reads, so that the silent switch does not mute a reply, except while `micHeld` in `mic_hold.js` says that the page holds a microphone's stream.
The page keeps that stream for `HOLD_MS` after a dictation, except in the Android app, where `dictation.js` lets it go at once, however the listening ends (`stopListening` when the screen goes off): on the Pixel the phone stayed in call mode while the stream was held, and the volume keys changed the call volume during a reading.
`appPlayer` sends the pieces to the Android app ([android.md](android.md#the-assistant-gesture-and-reading-aloud)).
A quick answer over the lock screen goes through `readAnswer` in `read_aloud.js`, a reader beside the speaker's with an `appPlayer` of its own, since a player remembers one reading.
When the phone's own voice reads the answer, the app starts it from the `assist-state`, so the page calls `holdForAnswer` just before that and `answerSpoken` when the app's `speech` message says that the reading is over, or after `ANSWER_READ_MS` if none comes.
With either voice a reply that is being read stops for the answer, and the speaker's queue waits until the answer has ended.
From the moment a gesture's words are being looked at until its answer, or the news that there is none, `awaitAnswer` holds the speaker's queue as well, so a reply that arrives in between is read after the answer and neither cuts the other off.
When read-aloud is on and no voice can read the answer, `assist-state` carries the reason of `whyNot/2` as `silent`, and the cover says so.

Tests: `test/joseph/speech_test.exs` and `test/joseph_web/controllers/speech_controller_test.exs` on the server, with a stand-in for the service from `test/support/speech_helpers.ex`, `assets/test/server_voice.test.mjs` for the reader, the pieces and the WAV parser, `server_voice_dom.test.mjs` for both players in Chromium, and the flake check `speech` (`nix/tests/speech.nix`) for the options and for the service with the real voice.

Measured on 24 December 2026, on a processor with 8 cores and 16 threads and a load average of about 20.
A piece took this long to make, by threads:

| Characters | 1 thread | 2 threads | 4 threads |
| --- | --- | --- | --- |
| 17 | 0.16 to 0.19 s | 0.10 to 0.11 s | 0.07 to 0.11 s |
| 99 | 0.48 to 0.53 s | 0.34 to 0.39 s | 0.24 to 0.27 s |
| 288 | 1.28 to 1.56 s | 0.83 to 1.01 s | 0.67 to 0.71 s |

In Chromium, playback began 119 to 386 ms after a short reply appeared on the page and 274 to 693 ms after a long one, and in the app on an emulator after 283 to 414 ms and 395 to 703 ms.
The sound is heard about 0.1 s later: the output's own delay and the 40 ms before the first word.
Memory was 282 to 363 MB with one voice.

### Live text (phase C, part one)

Live text (phase C, part one): with `:interim_url` (`JOSEPH_WHISPER_INTERIM_URL`, `joseph-whisper-interim.service` with base.en), the channel runs a live pass each `:interim_every` ms of new audio (`JOSEPH_DICTATION_INTERIM_EVERY`, 1000 by default; `JOSEPH_DICTATION_INTERIM=0` turns live text off) (`Joseph.Dictation.interim/2`, `:interim` in the GPU queue, dropped while it is busy) and pushes `interim` (`seq`, `stable`, `tentative`) from `Joseph.Dictation.Interim`, which settles words by LocalAgreement-2, aligning them by text and using Whisper's times only to cut the window.
The page says `stopping` when the user stops, a pass running at `stop` is killed, and no `interim` comes after `final`.
The hook shows it in `<id>-dictation-live` (`assets/js/live_text.js`), never in the box.
Live passes must not go to the final pass's `whisper-server`, which finishes a pass whose caller has gone.
`test/joseph/dictation/live_interim_test.exs` (tag `:whisper`) measures it on real engines.
Not built: resuming after a dropped connection and auto-stop on silence (the rest of phase C), and the opt-in Claude pass.
