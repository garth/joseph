// Joseph as the phone's digital assistant (issue #52). Holding the power
// button, or whatever gesture Android gives the assistant, opens the
// Android app, which tells the page {type: "assist"}. The conversation's
// message box then starts a dictation by itself, which a pause ends
// (pause.js) or a tap on the panel, since Android tells an app nothing of
// the button being let go. Its words go into the box as any dictation's
// do, and if the box was empty they are sent:
//
//   * With the phone unlocked, after a short countdown above the box,
//     which shows the words and a bar that fills up, and which "Don't
//     send", a touch on the box or a key stops, leaving the words there to
//     edit. So does anything that means the user is no longer watching it
//     or has moved on: the page going out of sight (the phone locking),
//     the phone's screen going off, or another dictation starting. At the
//     end it sends only from a page in sight, with no dictation running
//     and no files waiting to go with the words.
//   * Over the lock screen, the app covers the conversation with a screen
//     of its own, and sending waits for the phone to be unlocked: the
//     app asks Android to show the unlock, and once the user has unlocked
//     the same countdown runs. Android's prompt covers the app's screen
//     and takes every touch, so an unlock alone is no sign that the user
//     wants the words sent, and until then they had no way to say no. If
//     they back out of the unlock, the words stay in the box and the
//     app's screen offers to unlock or to throw them away. A later unlock
//     for some other reason sends nothing: the app says "unlocked" only of
//     an unlock asked for these words and not given up since (Unlocks in
//     the Android app).
//
// The screen going off means stop, at any point before the words have
// gone: while Joseph listens, while the words are written down, while they
// wait for the server or for the unlock, and during the countdown. It is
// how a user who has thought better of it puts the phone away (the power
// button), and a screen that goes off by itself cannot be told from that.
// The words stay in the box, nothing waits for an unlock any more, and the
// app's screen goes, so that the phone wakes to its own lock screen
// (giveUp).
//
// Over the lock screen the app shows the words as they are heard, from the
// live text, and then the final ones. It is only ever told the words of
// the gesture's own dictation, never what else the box holds.
//
// Words a gesture leaves in the box unsent are not a draft of the user's.
// The next gesture clears them, so that it is sent like any other, unless
// the user has changed the box since (leftWords).
//
// Nor are words that may not be the user's: Whisper makes words up from
// noise ("Thank you.", "I have a question."), so words heard with little
// clear speech (pause.js's heard().faint), or that are only one of the
// phrases it is known to make up (madeUp), stay in the box unsent, with a
// hint to check them. Over the lock screen the app shows them and offers
// to unlock and send them, or to throw them away.
//
// A locked phone can be given a quick answer without being unlocked (the
// quick lane, Joseph.QuickAnswers on the server). When the app says the
// gesture came over the lock screen and the server offers the lane, the
// page first asks the server, on the dictation's own channel, whether the
// words are a question it may answer there: a sum, a conversion, the time,
// the weather or a short general question. The server judges the text it
// wrote down itself, so the page sends no words with the question. An
// answer goes to the app's screen, which shows it. If reading aloud is on
// the app also plays the server's voice reading it (read_aloud.js's
// readAnswer), or reads it in the phone's own where that is the one
// that reads. The screen has "Done" and "Ask Joseph": the first throws the
// words away, the second unlocks and sends them to Joseph as above.
// Nothing of the exchange reaches Joseph's conversation otherwise.
// Anything the server will not answer, and an answer that does not come
// in QUICK_WAIT_MS, goes on to the unlock as before. The screen stays on
// while the server decides and while the answer is read aloud
// (wake_lock.js), because the screen going off ends both.
//
// Where the app can show the server that the phone is unlocked
// (Joseph.Phone.Unlock on the server, UnlockKey in the app), the words
// are sent with its proof. The dictation's final text comes with a nonce,
// and when the words are about to go, the page has the app sign the nonce
// and the words with a key that Android lets it use only while the phone
// is unlocked. The signature goes to the server with the message, in the
// form's hidden field, and the server takes the message only if it holds.
// Without a nonce the field says only that the gesture is sending, which
// the server lets through for a phone that gave it no such key. If the
// app cannot sign (the phone is locked after all), the words stay in the
// box, unsent.
//
// The send also carries what the app said of the lock, in a hidden field
// of its own: `locked` from "assist" and `was` from "unlocked". The server
// writes it to its log and decides nothing by it.
//
// A draft already in the box is never sent this way: the words are added
// to it and the user sends it themselves. The box counts as a draft if it
// held anything when the dictation started or holds more than its words
// when it ends (something shared into the box meanwhile), and so do files
// waiting to be sent with the message.
//
// A gesture the page cannot take at once (the conversation still being
// drawn) waits for as long as the app does (ASSIST_WAIT_MS), then is
// dropped. On the login page the app is told, so its screen can say so.
//
// The messages with the app (android.js lists the others):
//
//   app -> page   {type: "assist", locked}
//                                       the assistant gesture: start a
//                                       dictation in the conversation; sent
//                                       again after each hello until taken.
//                                       `locked` is true when the app shows
//                                       over the lock screen (from
//                                       APP_QUICK_SINCE)
//   page -> app   {type: "assist-taken"}
//                                       the page has started it
//   page -> app   {type: "assist-state", state, text}
//                                       how the dictation stands, for the
//                                       app's screen over the lock screen:
//                                       "listening" and "transcribing"
//                                       (each with the words heard so far
//                                       as text, once there are any),
//                                       "sending", "kept" (the words are
//                                       in the box, unsent), "draft"
//                                       (added to a draft), "nothing"
//                                       (nothing was heard), "error" (text
//                                       says what),
//                                       "long" (the dictation ran to its
//                                       longest and its words were kept),
//                                       "unsure" (the words, in text, may
//                                       not be the user's and were kept),
//                                       "asking" (the server is deciding
//                                       whether it may answer the words,
//                                       in text, over the lock screen),
//                                       "answer" (text is its answer.
//                                       `speak` says whether to read it
//                                       aloud in the phone's own voice, and
//                                       `play`, from APP_PLAY_SINCE, that
//                                       the page will send it to be played
//                                       in the server's. `silent` is there
//                                       when read-aloud is on and no voice
//                                       reads it, and says why, as whyNot()
//                                       in read_aloud.js does), "login" (the
//                                       page wants a login first), "sent"
//                                       (`aloud` says whether the reply will
//                                       be read aloud) or "idle" (nothing is
//                                       going on, so the app's screen goes)
//   app -> page   {type: "assist-stop"} the app's screen was tapped: stop
//                                       listening
//   app -> page   {type: "assist-discard"}
//                                       throw the kept words away
//   page -> app   {type: "unlock"}      the words are ready to send. Asked
//                                       once more as they go, if the server
//                                       wants no proof
//   app -> page   {type: "unlocked", was}
//                                       the phone is unlocked: "open" if
//                                       it already was, "locked" if the
//                                       user has just unlocked it. "open"
//                                       also answers an "answer" that came
//                                       once the phone was unlocked
//   app -> page   {type: "unlock-failed", answer}
//                                       the user did not unlock. `answer`
//                                       is true when it is about an
//                                       "answer" that came to a phone
//                                       locked again meanwhile, which the
//                                       app does not show
//   page -> app   {type: "unlock-proof", id, nonce, text}
//                                       sign the server's nonce and the
//                                       words about to be sent, to show
//                                       that the phone is unlocked
//   app -> page   {type: "unlock-proof", id, origin, signature}
//                                       the signature, in Base64, and the
//                                       server's address it was made for;
//                                       or {..., id, failed: true} when
//                                       the app could not sign
//   app -> page   {type: "screen-off"}  the phone's screen went off, which
//                                       ends the gesture: nothing it heard
//                                       is sent. Also said when the app
//                                       stops showing while Joseph listens
//
// And for the settings (AssistantSetting):
//
//   page -> app   {type: "assistant-state"}
//   app -> page   {type: "assistant", held}
//                                       whether Joseph is the phone's
//                                       digital assistant now
//   page -> app   {type: "assistant-settings"}
//                                       open Android's settings, where the
//                                       user chooses the assistant (an app
//                                       cannot choose itself)
//
// The pure parts (assistStep, afterText) are tested in node, in
// assets/test/assist.test.mjs, and the countdown in a browser, in
// assets/test/countdown_dom.test.mjs and read_aloud_dom.test.mjs.

import {appSince, hasApp, onApp, tellApp} from "./android.js"
import {PAUSE} from "./pause.js"
import {answerSpoken, awaitAnswer, engine, holdForAnswer, readAloudOn, readAnswer, stopAnswer, whyNot} from "./read_aloud.js"
import {screenReason, QUICK_ANSWER} from "./wake_lock.js"

// The first version of the Android app that can be the assistant.
export const APP_ASSIST_SINCE = [0, 4, 1]

// The first version of the Android app that says whether the gesture came
// over the lock screen and shows a quick answer there.
export const APP_QUICK_SINCE = [0, 5, 0]

// How long the page waits for the server's answer to a quick question, in
// milliseconds. The server gives up a second sooner (the `wait` of
// Joseph.QuickAnswers).
export const QUICK_WAIT_MS = 10_000

// The id the app reads a quick answer aloud under (Assist.ANSWER_ID in the
// Android app), and the longest the screen stays on for it, in
// milliseconds, if the app never says that it has finished.
export const ANSWER_ID = "quick-answer"
export const ANSWER_READ_MS = 90_000

// How long the page waits for the app to sign the proof that the phone is
// unlocked, in milliseconds.
export const PROOF_WAIT_MS = 5000

// How long the countdown before sending lasts, in seconds.
export const SEND_AFTER = 3

// How long the countdown's box waits for the message it sent to show in
// the conversation before it goes, in milliseconds.
export const GIVE_WAY_MS = 1000

// How long a gesture waits for the page to take it, in milliseconds. The
// app waits as long (Assist.WAIT_MS in the Android app).
export const ASSIST_WAIT_MS = 15_000

// What to do with the gesture on this page. A message box for Joseph's
// conversation starts the dictation. The conversation while it is still
// being drawn, and the login page, wait for it. Any other page goes to
// the conversation.
export function assistStep({joseph, path}) {
  if (joseph) return "start"
  if (path === "/" || path === "/login" || path.startsWith("/login/")) return "wait"
  return "home"
}

// What follows the dictation's final text: it is sent if it was all the
// box held, from start to end, with no files waiting, added to a draft
// otherwise, and with no words nothing is. `box` is what the box holds
// now, with the words in it; left out, only `wasEmpty` counts. Words of a
// dictation that ran to its longest (pause.js) are kept ("long"), and so
// are words heard faintly or made up ("unsure").
export function afterText({text, wasEmpty, box, attached = false, limited = false, faint = false}) {
  if (!text || !text.trim()) return "nothing"
  if (limited) return "long"
  if (!wasEmpty || attached) return "draft"
  if (box !== undefined && box.trim() !== text.trim()) return "draft"
  if (faint || madeUp(text)) return "unsure"
  return "send"
}

// What Whisper writes from silence or noise, learnt from the subtitles it
// was trained on, as the words are once case, punctuation and spaces are
// gone. Only the whole of a dictation counts: "Thank you, that's all" is
// the user's.
const MADE_UP = new Set([
  "",
  "you",
  "thank you",
  "thank you very much",
  "thank you so much",
  "thanks",
  "thanks for watching",
  "thank you for watching",
  "thanks for listening",
  "thank you for listening",
  "please subscribe",
  "subscribe",
  "like and subscribe",
  "bye",
  "bye bye",
  "goodbye",
  "okay",
  "ok",
  "oh",
  "so",
  "hmm",
  "um",
  "uh",
  "i have a question",
  "im sorry",
  "subtitles by the amaraorg community",
  "music",
  "applause",
  "silence",
])

export function madeUp(text) {
  const words = String(text)
    .toLowerCase()
    .replace(/[^\p{L}\p{N}\s]/gu, "")
    .replace(/\s+/g, " ")
    .trim()
  return MADE_UP.has(words)
}

// Whether files are waiting to be sent with the box's message: the form
// says so (JosephWeb's composer sets data-has-attachments, and
// data-unconfirmed for those of a message the server was too slow to
// confirm).
function attached(box) {
  const form = box && box.form
  return Boolean(form && (form.hasAttribute("data-has-attachments") || form.hasAttribute("data-unconfirmed")))
}

// The Dictation hooks of message boxes for Joseph's conversation.
const hooks = new Set()
// When the gesture waiting to be taken came, or null.
let pending = null
// What the app said of whether that gesture came over the lock screen:
// undefined from an app too old to say.
let pendingLocked
let installed = false

function install() {
  if (installed) return
  installed = true
  onApp("assist", ({locked}) => {
    pending = Date.now()
    pendingLocked = locked
    take()
  })
  onApp("assist-stop", () => {
    for (const hook of hooks) if (hook.assisting && hook.state === "listening") hook.stop("app-stop")
  })
  onApp("assist-discard", () => {
    for (const hook of hooks) discard(hook)
  })
  onApp("unlocked", ({was}) => {
    for (const hook of hooks) unlocked(hook, was)
  })
  onApp("screen-off", () => {
    // A gesture no message box has taken yet is not to start one listening
    // now. The app has dropped it too.
    pending = null
    for (const hook of hooks) {
      // Nobody can see that Joseph listens. The words are not ready yet:
      // assistFinished gives them up when they are.
      if (hook.assisting) {
        hook.screenWentOff = true
        hook.stopListening("screen-off")
      }
      // An answered question is finished with: its words do not stay in
      // the box as a draft.
      if (hook.answered) discard(hook)
      else if (hook.countdown || hook.proving || hook.waiting) giveUp(hook)
    }
  })
  onApp("speech", ({id, state}) => {
    if (id !== ANSWER_ID || state === "start") return
    answerSpoken()
    letScreenGo()
  })
  onApp("unlock-failed", ({answer}) => {
    for (const hook of hooks) {
      if (hook.quick) hook.quick.backedOut = true
      // With an answer on the app's screen, a cancelled unlock ("Ask
      // Joseph") changes nothing: the answer stays there and its question
      // is still answered. Only an answer the app could not show, because
      // the phone was unlocked meanwhile and has locked again, leaves the
      // question waiting.
      if (hook.answered && answer === true) {
        hook.answered = false
        hook.waiting = "unlock"
        answerOver()
        notUnlocked(hook)
      } else notUnlocked(hook)
    }
  })
}

// The user backed out of the unlock: the words stay in the box until they
// ask for them to go, which the app's screen offers.
function notUnlocked(hook) {
  if (hook.waiting !== "unlock") return
  hook.waiting = "unlock-again"
  report(hook, "kept")
  hook.hint("Unlock the phone to send this")
}

// The screen went off before the words had gone: the user has put the
// phone away, so nothing is to send them any more but the user's own
// press of Send. They stay in the box, and the app's screen goes. A page
// of its own on waking, with a button that unlocks and sends, would sit
// between the user and an ordinary unlock.
function giveUp(hook) {
  settle(hook)
  stopCountdown(hook)
  hook.proof = null
  report(hook, "idle")
  hook.say("Not sent")
}

// The gesture can come before any message box is drawn (the app sends it
// after the page's first hello), so the page listens from the start.
install()

function take() {
  if (pending === null) return
  if (Date.now() - pending > ASSIST_WAIT_MS) {
    pending = null
    return
  }
  const hook = [...hooks][0]
  const path = window.location.pathname
  const step = assistStep({joseph: Boolean(hook), path})
  if (step === "home") return window.location.assign("/")
  if (step !== "start") {
    if (path !== "/") report(null, "login")
    return
  }
  pending = null
  tellApp({type: "assist-taken"})
  // Whatever an earlier gesture left waiting (an unlock not given, a
  // countdown) is over: this one's words decide what is sent. A question
  // that was answered is finished with, and its words leave the box, so
  // that the next one is not taken for an addition to a draft.
  for (const each of hooks) {
    if (each.answered) forget(each)
    settle(each)
    each.screenWentOff = false
    stopCountdown(each)
    each.proof = null
  }
  // For the server's log alone: what the app says of the lock.
  hook.lockReport = {locked: pendingLocked}
  hook.assist({locked: pendingLocked === true})
}

// Nothing waits for an unlock or for a quick answer any more.
function settle(hook) {
  hook.waiting = null
  hook.quick = null
  hook.answered = false
  awaitAnswer(false)
  answerOver()
  stopProving(hook)
}

// The screen is kept on for a quick answer. The dictation gives its own
// reason back as the server is asked, and an answer is no reading of the
// speaker's in read_aloud.js.
const screenOn = screenReason(QUICK_ANSWER)
let screenTimer = null

function letScreenGo() {
  window.clearTimeout(screenTimer)
  screenOn(false)
}

// The answer is finished with: nothing more of it is read.
function answerOver() {
  stopAnswer()
  letScreenGo()
}

// A message box for Joseph's conversation was drawn. A gesture that came
// before it starts now.
export function assistMounted(hook) {
  install()
  hooks.add(hook)
  take()
}

export function assistDestroyed(hook) {
  hooks.delete(hook)
  stopCountdown(hook)
  if (leaving) leaving()
  awaitAnswer(false)
  answerOver()
}

// Whether a gesture's dictation is going on, its words are about to be
// sent (counted down, waiting for the unlock or being signed for), or the
// server is asked for a quick answer or has given one that is still on
// the app's screen. A reload of the page would lose them (stale_page.js).
// An answer leaves with "Done", an unlock, a new gesture or the screen
// going off, so it does not hold the reload back for long.
export function assistBusy() {
  return [...hooks].some(hook =>
    Boolean(
      hook.assisting || hook.countdown || hook.waiting === "unlock" || hook.quick || hook.answered || hook.proving
    )
  )
}

// Where the words a gesture left in the box are kept, so that they are
// still known as such after a reload, which brings the box's text back.
const LEFT = "joseph:assist-left"

// A gesture's words are all the box holds, and they may stay there unsent.
function leave(hook, words) {
  hook.left = words
  try {
    window.localStorage.setItem(LEFT, words)
  } catch (_error) {}
}

// The user has typed in the box, or its message has gone: what it holds
// from now on is theirs.
export function boxTouched(hook) {
  if (!hooks.has(hook)) return
  hook.left = null
  try {
    window.localStorage.removeItem(LEFT)
  } catch (_error) {}
}

// The hook has changed the words itself: a correction that came after the
// final text.
export function boxCorrected(hook, before, after) {
  if (leftWords(hook) === before) leave(hook, after)
}

function leftWords(hook) {
  if (typeof hook.left === "string") return hook.left
  try {
    return window.localStorage.getItem(LEFT)
  } catch (_error) {
    return null
  }
}

// Whether all the box holds is words an earlier gesture left there, which
// the user has not touched: the next gesture's dictation clears them. With
// files waiting to go with them they are a message the user is writing.
export function leftFromGesture(hook) {
  const box = hook.box()
  const words = leftWords(hook)
  return Boolean(box && words && box.value === words && !attached(box))
}

// Tells the app how the dictation stands, for its screen over the lock
// screen. Nothing happens in a browser.
export function report(hook, state, text, more = {}) {
  // From a gesture over the lock screen until the server has decided, its
  // words may get a quick answer, which replies in the conversation wait
  // for. An answer is let go of once it is being read (askQuick).
  const heard = state === "listening" || state === "transcribing"
  if (state !== "answer") awaitAnswer(state === "asking" || (heard && Boolean(hook?.assisting?.locked)))
  tellApp({type: "assist-state", state, ...(text === undefined ? {} : {text}), ...more})
}

// The dictation the gesture started has its final text, which the hook
// has put in the box. `quick`, given when the gesture came over the lock
// screen and the server offers the quick lane, asks the server about the
// words and resolves to its reply, or to null when none came.
// `proof` is the server's nonce for showing that the phone is unlocked
// when these words are sent, if it asks for that.
export function assistFinished(
  hook,
  {text, wasEmpty, limited = false, faint = false, quick = null, proof = null},
) {
  const box = hook.box()
  const next = afterText({text, wasEmpty, box: box ? box.value : undefined, attached: attached(box), limited, faint})
  settle(hook)
  hook.proof = typeof proof === "string" && proof !== "" ? proof : null
  if (next === "long" || next === "unsure" || next === "send") {
    if (wasEmpty && box && box.value.trim() === text.trim()) leave(hook, box.value)
  }
  // The screen went off before the words were ready.
  if (hook.screenWentOff) return giveUp(hook)
  if (next === "nothing") return report(hook, "nothing")
  if (next === "long") {
    report(hook, "long")
    return hook.hint(`Stopped after ${PAUSE.longestMs / 1000} seconds, and not sent`)
  }
  // What else the box holds is not shown over the lock screen.
  if (next === "draft") return report(hook, "draft")
  if (next === "unsure") {
    // Kept as words the user did not unlock for are: the app's screen
    // shows them and its unlock sends them, and a discard clears them.
    hook.waiting = "unlock-again"
    report(hook, "unsure", text)
    return hook.hint("Not sent: check that these are your words")
  }
  if (quick && hasApp() && appSince(APP_QUICK_SINCE)) return askQuick(hook, text, quick)
  toUnlock(hook, text)
}

// The words are ready to go, once the phone is unlocked for them.
function toUnlock(hook, text) {
  hook.waiting = "unlock"
  report(hook, "sending", text)
  // In a browser there is no lock screen to ask about.
  if (hasApp()) tellApp({type: "unlock"})
  else unlocked(hook)
}

// Over the lock screen the server is asked first whether it may answer
// the words there. Meanwhile the app's screen shows them and offers the
// unlock, which sends them to Joseph without waiting for the answer. A
// reply that comes after the user has unlocked, thrown the words away or
// made a new gesture is dropped.
function askQuick(hook, text, quick) {
  const asked = {backedOut: false}
  hook.quick = asked
  hook.waiting = "unlock-again"
  screenOn(true)
  report(hook, "asking", text)
  quick().then(reply => {
    if (hook.quick !== asked || hook.waiting !== "unlock-again") return
    hook.quick = null
    const answer = reply && reply.lane === "quick" && typeof reply.answer === "string" ? reply.answer.trim() : ""
    const voice = readAloudOn() ? engine() : null
    // An app that never says the answer is over holds neither the screen
    // nor the replies that wait for it.
    const enough = () => {
      answerSpoken()
      letScreenGo()
    }
    if (answer !== "" && voice) screenTimer = window.setTimeout(enough, ANSWER_READ_MS)
    else letScreenGo()
    if (answer === "") {
      if (!asked.backedOut) return toUnlock(hook, text)
      // The user has already backed out of an unlock for these words.
      hook.waiting = "unlock"
      return notUnlocked(hook)
    }
    hook.answered = true
    const how = voice === "server" ? {speak: false, play: true} : {speak: voice === "app"}
    // Not read though the user has it on: the app's screen says why.
    if (readAloudOn() && !voice) how.silent = whyNot()
    if (voice === "app") holdForAnswer(letScreenGo)
    report(hook, "answer", answer, how)
    if (voice === "server") readAnswer(ANSWER_ID, answer, letScreenGo)
    awaitAnswer(false)
  })
}

// The phone is open for these words, whether the user has just unlocked it
// or it already was. Either way there is a moment to stop them.
function unlocked(hook, was) {
  if (hook.waiting !== "unlock" && hook.waiting !== "unlock-again") return
  // The answer that let these words go. Asking once more as they are sent
  // (askOpen) would only ever say that the phone was open.
  if (hook.lockReport) hook.lockReport.was = was
  settle(hook)
  countdown(hook)
}

function send(hook) {
  // "Send now" pressed as the words are being signed for.
  if (hook.proving) return
  if (hook.countdown) hook.countdown.over()
  const box = hook.box()
  if (!box || !box.form || box.value.trim() === "") {
    stopCountdown(hook)
    return report(hook, "idle")
  }
  if (held(hook, box)) return keep(hook)
  const nonce = hook.proof
  hook.proof = null
  // A browser has no app to ask. The send still says that the gesture
  // made it.
  if (!hasApp()) return submit(hook, box, "1")
  prove(hook, box, nonce, 2)
}

// Files attached meanwhile would go with the words unseen, and the user
// is not watching a page out of sight or one taking a new dictation. With
// no connection to the server nothing would go at all.
function held(hook, box) {
  return (
    attached(box) ||
    document.visibilityState !== "visible" ||
    hook.state !== "idle" ||
    !window.liveSocket?.isConnected()
  )
}

// The words as the server will read them: it takes the white space from
// around a message, and the signature is over what is left. Elixir's
// String.trim takes Unicode's White_Space, which has U+0085 and not
// U+FEFF, and JavaScript's trim is the other way round.
export function spoken(text) {
  return text.replace(/\r\n/g, "\n").replace(/^\p{White_Space}+|\p{White_Space}+$/gu, "")
}

function wording(box) {
  return spoken(box.value)
}

// Sends the box's words as the gesture's, with `mark` in the form's
// hidden field for this one send: the app's proof, or "1" for none.
function submit(hook, box, mark) {
  const panel = endCountdown(hook)
  if (panel) giveWay(panel)
  const field = box.form.querySelector("[data-assist-mark]")
  const lock = box.form.querySelector("[data-assist-lock]")
  if (field) field.value = mark
  if (lock && hook.lockReport) lock.value = JSON.stringify(hook.lockReport)
  box.form.requestSubmit()
  // LiveView has read the form by now. What the user sends next is their
  // own.
  if (field) field.value = ""
  if (lock) lock.value = ""
  // Whether the reply will be read decides whether the app keeps itself
  // allowed to play it should the screen go off first.
  report(hook, "sent", undefined, {aloud: readAloudOn() && engine() !== null})
}

// Has the app sign `nonce` and the words, then sends them with the
// signature. A correction that changes the words meanwhile has them
// signed once more. Where the server gave no nonce, because it asks this
// phone for no proof, the app only says whether the phone is still open
// (askOpen). The user's own typing stops it, as it stops the countdown,
// and so does a new gesture or a discard (stopProving).
function prove(hook, box, nonce, tries) {
  const text = wording(box)
  const typed = () => {
    if (hook.ours || hook.proving !== proving) return
    keep(hook)
  }
  const proving = {stop: () => box.removeEventListener("input", typed)}
  hook.proving = proving
  box.addEventListener("input", typed)
  const answer = nonce ? askProof(nonce, text) : askOpen()
  answer.then(proof => {
    if (hook.proving !== proving) return
    stopProving(hook)
    if (box.value.trim() === "") {
      stopCountdown(hook)
      return report(hook, "idle")
    }
    if (!proof) {
      keep(hook)
      return hook.hint("Not sent: the phone did not show that it was unlocked")
    }
    if (held(hook, box)) return keep(hook)
    if (!nonce) return submit(hook, box, "1")
    if (wording(box) === text) return submit(hook, box, JSON.stringify({nonce, ...proof}))
    if (tries > 1) return prove(hook, box, nonce, tries - 1)
    keep(hook)
  })
}

function stopProving(hook) {
  const proving = hook.proving
  if (!proving) return
  hook.proving = null
  proving.stop()
}

let asked = 0

// Asks the app for its signature over `nonce` and `text`: resolves to
// {origin, signature}, or to null when the app could not sign or did not
// answer in PROOF_WAIT_MS.
function askProof(nonce, text) {
  return new Promise(resolve => {
    const id = ++asked
    let stop = () => {}
    const done = proof => {
      window.clearTimeout(timer)
      stop()
      resolve(proof)
    }
    const timer = window.setTimeout(() => done(null), PROOF_WAIT_MS)
    stop = onApp("unlock-proof", reply => {
      if (reply.id !== id) return
      const whole = typeof reply.origin === "string" && typeof reply.signature === "string" && !reply.failed
      done(whole ? {origin: reply.origin, signature: reply.signature} : null)
    })
    tellApp({type: "unlock-proof", id, nonce, text})
  })
}

// Asks the app whether the phone is still unlocked with its screen on,
// the way the unlock before the countdown was asked for: the app hears of
// the power button some time after it was pressed, but knows at once that
// the screen is off. Resolves to true, or to false when it is not or the
// app did not answer in PROOF_WAIT_MS.
function askOpen() {
  return new Promise(resolve => {
    let stops = []
    const done = open => {
      window.clearTimeout(timer)
      stops.forEach(stop => stop())
      resolve(open)
    }
    const timer = window.setTimeout(() => done(false), PROOF_WAIT_MS)
    stops = [onApp("unlocked", () => done(true)), onApp("unlock-failed", () => done(false))]
    tellApp({type: "unlock"})
  })
}

// The countdown is stopped and the words stay in the box, unsent. Until
// the form has gone it is not too late: the app may still be signing.
function keep(hook) {
  stopCountdown(hook)
  stopProving(hook)
  report(hook, "kept")
  hook.say("Not sent")
}

function discard(hook) {
  if (!hook.waiting) return
  forget(hook)
  report(hook, "idle")
}

// Throws the kept words away.
function forget(hook) {
  settle(hook)
  stopCountdown(hook)
  hook.proof = null
  const box = hook.box()
  if (box) hook.write(box, "", 0)
}

// The countdown above the box, which shows the words that will go, all of
// them, and sends when its bar is full. The box floats over the end of
// the conversation as the "Working" line does (underlay.js): `data-shown`
// says whether it shows, and app.css brings it in and takes it away.
//
// The bar and the send go by one clock, which starts two frames after the
// box is shown: the first frame draws it, and by the second it is on the
// screen. So a page that is slow to come back after the unlock still
// gives the user the whole time to say no. A page that has not drawn both
// by the time the countdown would last sends nothing, and nor does one
// with no such box, since the user could neither see the words nor stop
// them.
function countdown(hook) {
  const panel = document.getElementById(hook.el.dataset.assist || "")
  if (!panel) return keep(hook)
  stopCountdown(hook)
  if (leaving) leaving()
  const box = hook.box()
  const words = panel.querySelector("[data-assist-words]")
  const bar = panel.querySelector("[data-assist-bar] > *")
  const showWords = () => words && (words.textContent = box ? box.value.trim() : "")
  showWords()
  for (const run of bar?.getAnimations?.() ?? []) run.cancel()
  panel.removeAttribute("data-gave-way")
  show(panel, true)
  // Read out once. The bar says the rest to those who see it.
  hook.say(`This will be sent in ${SEND_AFTER} seconds. Press Don't send to stop it.`)

  // Anything the user does to the box or the panel stops it, and the
  // words stay to be edited and sent by hand.
  const cancel = event => {
    if (event && event.type === "keydown" && ["Shift", "Control", "Alt", "Meta"].includes(event.key)) return
    if (event && event.target && event.target.closest && event.target.closest("[data-assist-send]")) return
    keep(hook)
  }
  const hidden = () => {
    if (document.visibilityState !== "visible") keep(hook)
  }
  // Push-to-talk or the microphone button starting a dictation.
  const dictating = event => {
    if (event.detail && event.detail.state === "starting") keep(hook)
  }
  const now = event => {
    event.preventDefault()
    send(hook)
  }
  const sendButton = panel.querySelector("[data-assist-send]")
  const cancelButton = panel.querySelector("[data-assist-cancel]")
  // The user's own typing comes as input events that the hook did not
  // write itself (corrections arriving during the countdown are its own).
  const typed = () => {
    if (hook.ours) showWords()
    else cancel()
  }
  const listeners = [
    [cancelButton, "click", cancel],
    [sendButton, "click", now],
    [box, "pointerdown", cancel],
    [box, "input", typed],
    [document, "keydown", cancel],
    [document, "visibilitychange", hidden],
    [window, "joseph:dictation", dictating],
  ].filter(([target]) => target)
  listeners.forEach(([target, type, fn]) => target.addEventListener(type, fn))

  const lasts = SEND_AFTER * 1000
  let timer = window.setTimeout(() => keep(hook), lasts)
  let frame = window.requestAnimationFrame(() => {
    frame = window.requestAnimationFrame(() => {
      window.clearTimeout(timer)
      running.run = fill(bar, lasts)
      timer = window.setTimeout(() => send(hook), lasts)
    })
  })
  const running = {
    panel,
    run: null,
    // No more time passes, and the bar stands where it is. The box can
    // still be stopped while the app signs for the words.
    over: () => {
      window.cancelAnimationFrame(frame)
      window.clearTimeout(timer)
      running.run?.pause()
    },
    end: () => {
      running.over()
      listeners.forEach(([target, type, fn]) => target.removeEventListener(type, fn))
    },
  }
  hook.countdown = running
}

// Fills the bar in `ms`, from the left as a file's upload does. It moves
// with reduced motion too, since it is what says how long is left.
function fill(bar, ms) {
  if (!bar || typeof bar.animate !== "function") return null
  const run = bar.animate([{width: "0%"}, {width: "100%"}], {duration: ms, fill: "forwards"})
  run.startTime = document.timeline.currentTime
  return run
}

// Shows the countdown's box or takes it away. One on its way out takes no
// press.
function show(panel, shown) {
  panel.inert = !shown
  panel.dataset.shown = String(shown)
}

// Ends the countdown and leaves its box where it is, for the caller to
// take away. Gives it back, or null when none was running.
function endCountdown(hook) {
  const running = hook.countdown
  if (!running) return null
  hook.countdown = null
  running.end()
  return running.panel
}

function stopCountdown(hook) {
  const panel = endCountdown(hook)
  if (panel) show(panel, false)
}

// Takes away a box that waits for its message, or null.
let leaving = null

// The words have gone. The box stays, with nothing on it to press, until
// they show in the conversation as a message, so that the room it gives
// back goes to the message growing in and the list does not sink and rise
// again (data-gave-way tells underlay.js to slide both alike). If none
// shows soon the box goes anyway.
function giveWay(panel) {
  const list = document.getElementById("messages")
  panel.inert = true
  const gone = () => {
    leaving = null
    window.clearTimeout(timer)
    watch.disconnect()
    show(panel, false)
  }
  const watch = new MutationObserver(changes => {
    if (!changes.some(change => change.addedNodes.length > 0)) return
    panel.setAttribute("data-gave-way", "")
    gone()
  })
  if (list) watch.observe(list, {childList: true})
  const timer = window.setTimeout(gone, list ? GIVE_WAY_MS : 0)
  leaving = gone
}

// The settings' section (#settings-assistant), shown in the Android app
// alone: whether Joseph is the phone's assistant, and a button to
// Android's settings, where the user chooses. It asks again when the user
// comes back from them.
export const AssistantSetting = {
  mounted() {
    if (!hasApp() || !appSince(APP_ASSIST_SINCE)) return
    this.el.hidden = false
    this.state = this.el.querySelector("[data-assistant-state]")
    this.button = this.el.querySelector("[data-assistant-open]")
    this.button.addEventListener("click", () => tellApp({type: "assistant-settings"}))
    this.unlisten = onApp("assistant", ({held}) => {
      this.state.textContent = held
        ? "Joseph is this phone's assistant."
        : "Joseph is not this phone's assistant. In Android's settings, choose Joseph as the digital assistant app."
    })
    this.ask = () => {
      if (document.visibilityState === "visible") tellApp({type: "assistant-state"})
    }
    document.addEventListener("visibilitychange", this.ask)
    this.ask()
  },

  destroyed() {
    if (this.unlisten) this.unlisten()
    if (this.ask) document.removeEventListener("visibilitychange", this.ask)
  },
}
