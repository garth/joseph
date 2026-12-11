// What the microphone gives, made into what the server takes: 16 kHz
// mono 16-bit PCM in frames of about 100 ms, each with its number in
// front. Nothing here needs a browser, so assets/test/pcm.test.mjs tests
// it in node.

export const RATE = 16000
export const FRAME_SAMPLES = 1600

// Brings audio at the device's rate (48 kHz or 44.1 kHz, usually) down to
// 16 kHz. Each output sample is the mean of the input samples in its
// interval, which also filters out most of what is too high to keep. It
// is turned into source text for the AudioWorklet, so it refers to
// nothing outside itself. A device slower than 16 kHz is not handled.
export class Downsampler {
  constructor(from, to = 16000) {
    this.step = from / to
    this.pos = 0
    this.sum = 0
    this.count = 0
  }

  // Float samples in, 16-bit samples out: as many as this block makes,
  // which may be none.
  push(input) {
    const out = []
    for (let i = 0; i < input.length; i++) {
      this.sum += input[i]
      this.count++
      this.pos += 1
      if (this.pos >= this.step) {
        this.pos -= this.step
        const v = this.sum / this.count
        out.push(v <= -1 ? -32768 : v >= 1 ? 32767 : Math.round(v < 0 ? v * 32768 : v * 32767))
        this.sum = 0
        this.count = 0
      }
    }
    return Int16Array.from(out)
  }
}

// One frame for the channel: the frame's number as four bytes,
// big-endian, then the samples, little-endian.
export function frame(number, samples) {
  const buffer = new ArrayBuffer(4 + samples.length * 2)
  const view = new DataView(buffer)
  view.setUint32(0, number)
  for (let i = 0; i < samples.length; i++) view.setInt16(4 + i * 2, samples[i], true)
  return buffer
}

// The words of `text` put into `value` at `start`..`end`, with a space
// on either side where the words would otherwise run into what is there.
// Returns the new value and where the caret goes.
export function insertText(value, start, end, text) {
  text = text.trim()
  if (text === "") return {value, caret: end}
  const before = value.slice(0, start)
  const after = value.slice(end)
  const lead = before === "" || /\s$/.test(before) ? "" : " "
  const tail = after === "" || /^[\s.,;:!?)]/.test(after) ? "" : " "
  const inserted = lead + text + tail
  return {value: before + inserted + after, caret: before.length + lead.length + text.length}
}

// A level between 0 and 1 from the root mean square of a block, scaled so
// that speech moves the meter and room noise barely does.
export function level(samples) {
  if (samples.length === 0) return 0
  let sum = 0
  for (let i = 0; i < samples.length; i++) sum += samples[i] * samples[i]
  const rms = Math.sqrt(sum / samples.length)
  return Math.min(1, rms * 8)
}

// Minutes and seconds, for the time shown while the microphone is open.
export function clock(seconds) {
  const s = Math.max(0, Math.floor(seconds))
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`
}
