# Dictation

Speech to text in the message box: capture, Whisper, the correction pass and live text.

These are build notes for people and agents changing the code: what each part does, why it is the way it is, and what to check when it changes. Each sentence is on a line of its own, so that a change shows as one line in a diff. The moduledocs are the first reference for a single module, and the [design spec](../design-spec.md) says what the design is and why.

The user's and operator's guide is [dictation.md](../dictation.md).

## Dictation: `Joseph.Dictation`

### Capture and transcription (phase A)

`Joseph.Dictation`: speech to text in the message box, phase A of issue #70, documented with its hardware requirements in `docs/dictation.md`.
`config :joseph, :dictation` (`JOSEPH_WHISPER_URL` turns it on; `JOSEPH_LLM_URL`, `JOSEPH_DICTATION_CORRECTION`, `JOSEPH_DICTATION_CLAUDE`, `JOSEPH_DICTATION_MAX_SECONDS`; `services.joseph.dictation` in `nix/module.nix` sets them and adds `joseph-whisper.service` and `joseph-llm.service`, off by default).
The composer (`JosephWeb.ComposerComponents.composer/1`) draws a microphone (`<id>-mic` in `<id>-dictation`, owned by the `Dictation` hook in `assets/js/dictation.js`) when `Joseph.Dictation.enabled?/0`.
The hook asks its LiveView for a token (`dictation_token`, answered for every page by `JosephWeb.DictationHook`, five minutes, names the device), captures with an AudioWorklet (`assets/js/capture_worklet.js`, a Blob URL, with the pure code in `assets/js/pcm.js`) and streams numbered 100 ms frames of 16 kHz PCM over `dictation:<id>` on `JosephWeb.UserSocket` (`assets/js/user_socket.js`, shared with the terminal).
`JosephWeb.DictationChannel` keeps them in memory, one dictation per device (`Joseph.Dictation.Registry`), with limits on length, frame size and rate, and on `stop` runs `Joseph.Dictation.transcribe/2`: silence is answered without Whisper, and otherwise `Joseph.Dictation.Whisper` posts a WAV to `/inference` with the prompt from `Joseph.Dictation.Vocabulary` (the task in view, `dictation/glossary.md` in the vault, the repositories, open tasks and Joseph's names), through `Joseph.Dictation.GPU`, the one queue for GPU work.
Tests stub the engines with `Req.Test` (`Joseph.Dictation.Engines`, `Joseph.DictationHelpers`); `test/joseph/dictation/live_test.exs` (tag `:whisper`) runs recordings against a real `whisper-server` when `JOSEPH_TEST_WHISPER_URL` is set.

### Correction (phase B)

Phase B is the correction pass (`Joseph.Dictation.Correction`): misheard forms from the glossary and `Joseph.Dictation.Learned` (`learned.md`, `rejected.md` in the vault's `dictation` folder), then `Joseph.Dictation.Matcher` (a port of the benchmark's matcher, with `Joseph.Dictation.Phonetic` following Python jellyfish's Rust build and the SCOWL list in `priv/dictation/common_words.txt`), then `Joseph.Dictation.Checker`, the yes or no of `llama-server` on the doubtful matches through the GPU queue.
The few recent messages its prompt holds come from the session the user dictates into (`context[:session_id]`), or Joseph's conversation when there is none.
Joseph's events are read from their masked copies (`Joseph.History.Masks.swap/1`), cut after masking, and a message with no current copy is left out.
A task's events have no copies, so its user inputs and progress notes are masked on the spot with `Joseph.Secrets.masked/1`.
`Joseph.Sessions.recent_events_of/3` filters the event types in the query, so other events cannot crowd the messages out.
The checker puts the transcript, candidates, glossary and messages in escaped double quotes.
`Correction.correct/2` returns `fallback` (`nil`, `"queue"`, `"model"` or `"dropped"`), which the channel sends in `corrections` and `hint/1` in `assets/js/dictation.js` shows for four seconds in the message box unless an error is showing; `report/3` sends the `[:joseph, :dictation, :correction]` telemetry event and a debug line, counts only.
`Vocabulary.workspace_glossary/1` reads `dictation/workspaces/<name>.md` and `Vocabulary.harvest/1` takes terms from the workspace's README, CLAUDE and AGENTS files (cached in `:persistent_term` by file and mtime); `terms/1`, `match_terms/1` and `aliases/1` take the context.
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

### Live text (phase C, part one)

Live text (phase C, part one): with `:interim_url` (`JOSEPH_WHISPER_INTERIM_URL`, `joseph-whisper-interim.service` with base.en), the channel runs a live pass each `:interim_every` ms of new audio (`JOSEPH_DICTATION_INTERIM_EVERY`, 1000 by default; `JOSEPH_DICTATION_INTERIM=0` turns live text off) (`Joseph.Dictation.interim/2`, `:interim` in the GPU queue, dropped while it is busy) and pushes `interim` (`seq`, `stable`, `tentative`) from `Joseph.Dictation.Interim`, which settles words by LocalAgreement-2, aligning them by text and using Whisper's times only to cut the window.
The page says `stopping` when the user stops, a pass running at `stop` is killed, and no `interim` comes after `final`.
The hook shows it in `<id>-dictation-live` (`assets/js/live_text.js`), never in the box.
Live passes must not go to the final pass's `whisper-server`, which finishes a pass whose caller has gone.
`test/joseph/dictation/live_interim_test.exs` (tag `:whisper`) measures it on real engines.
Not built: resuming after a dropped connection and auto-stop on silence (the rest of phase C), and the opt-in Claude pass.
