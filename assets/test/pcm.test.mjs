// Run with `node --test assets/test/`. `mix test` runs it too, when Node.js
// is installed (test/joseph_web/assets_test.exs).

import assert from "node:assert/strict"
import {test} from "node:test"
import {Downsampler, frame, insertText, level, clock, FRAME_SAMPLES} from "../js/pcm.js"

const sine = (rate, hz, seconds, amplitude = 0.5) =>
  Float32Array.from({length: Math.round(rate * seconds)}, (_, i) => amplitude * Math.sin((2 * Math.PI * hz * i) / rate))

test("48 kHz comes down to 16 kHz, one sample in three, across block edges", () => {
  const down = new Downsampler(48000)
  const input = sine(48000, 440, 1)
  let total = 0
  for (let i = 0; i < input.length; i += 128) total += down.push(input.subarray(i, i + 128)).length
  assert.equal(total, 16000)
})

test("44.1 kHz comes down to 16 kHz without drifting", () => {
  const down = new Downsampler(44100)
  const input = sine(44100, 440, 2)
  let total = 0
  for (let i = 0; i < input.length; i += 128) total += down.push(input.subarray(i, i + 128)).length
  assert.ok(Math.abs(total - 32000) <= 1, `${total} samples`)
})

test("speech-band tones keep their level and a tone above 8 kHz is mostly filtered", () => {
  const peak = samples => Math.max(...samples.map(Math.abs))
  const low = Array.from(new Downsampler(48000).push(sine(48000, 300, 0.1)))
  const high = Array.from(new Downsampler(48000).push(sine(48000, 15000, 0.1)))
  assert.ok(peak(low) > 0.45 * 32767, `300 Hz peak ${peak(low)}`)
  assert.ok(peak(high) < 0.25 * 32767, `15 kHz peak ${peak(high)}`)
})

test("samples are clipped to 16 bits", () => {
  const out = new Downsampler(16000).push(Float32Array.from([2, -2, 1, -1, 0]))
  assert.deepEqual(Array.from(out), [32767, -32768, 32767, -32768, 0])
})

test("a frame is its number, big-endian, then little-endian samples", () => {
  const bytes = new Uint8Array(frame(258, Int16Array.from([1, -2])))
  assert.deepEqual(Array.from(bytes), [0, 0, 1, 2, 1, 0, 0xfe, 0xff])
  assert.equal(frame(0, new Int16Array(FRAME_SAMPLES)).byteLength, 3204)
})

test("dictated words go in at the caret with a space either side where needed", () => {
  assert.deepEqual(insertText("", 0, 0, " Hello there. "), {value: "Hello there.", caret: 12})
  assert.deepEqual(insertText("Say", 3, 3, "hello"), {value: "Say hello", caret: 9})
  assert.deepEqual(insertText("Say ", 4, 4, "hello"), {value: "Say hello", caret: 9})
  assert.deepEqual(insertText("Say now", 3, 3, "hello"), {value: "Say hello now", caret: 9})
  assert.deepEqual(insertText("Say.", 3, 3, "hello"), {value: "Say hello.", caret: 9})
  assert.deepEqual(insertText("Say XX now", 4, 6, "hello"), {value: "Say hello now", caret: 9})
  assert.deepEqual(insertText("Say", 3, 3, "   "), {value: "Say", caret: 3})
})

test("the level is 0 for silence and grows with loudness, up to 1", () => {
  assert.equal(level(new Float32Array(128)), 0)
  assert.ok(level(sine(16000, 440, 0.01, 0.01)) < level(sine(16000, 440, 0.01, 0.05)))
  assert.equal(level(sine(16000, 440, 0.01, 0.9)), 1)
})

test("the time is minutes and seconds", () => {
  assert.equal(clock(0), "0:00")
  assert.equal(clock(9.9), "0:09")
  assert.equal(clock(75), "1:15")
})

// The worklet's source, run with a stand-in for the audio thread.
import {WORKLET} from "../js/capture_worklet.js"

function loadWorklet(sampleRate) {
  let Processor = null
  const posted = []
  class AudioWorkletProcessor {
    constructor() {
      this.port = {postMessage: message => posted.push(message), onmessage: null}
    }
  }
  new Function("AudioWorkletProcessor", "registerProcessor", WORKLET)(AudioWorkletProcessor, (_name, cls) => (Processor = cls))
  const node = new Processor({processorOptions: {sampleRate}})
  return {node, posted}
}

test("the worklet sends 100 ms frames at 16 kHz, then what is left on flush", () => {
  const {node, posted} = loadWorklet(48000)
  const input = sine(48000, 440, 0.25)
  for (let i = 0; i < input.length; i += 128) assert.equal(node.process([[input.subarray(i, i + 128)]]), true)

  assert.equal(posted.length, 2)
  assert.ok(posted.every(m => m.samples.length === FRAME_SAMPLES && m.last === false && m.level > 0))

  node.port.onmessage({data: "flush"})
  assert.equal(posted.length, 3)
  assert.equal(posted[2].last, true)
  assert.equal(posted[2].samples.length, 4000 - 2 * FRAME_SAMPLES)
  assert.equal(node.process([[input.subarray(0, 128)]]), false)
})
