// The source of the AudioWorklet that captures the microphone for
// dictation (assets/js/dictation.js), made into a Blob URL there, because
// the page has only app.js to load scripts from. assets/test/pcm.test.mjs
// runs it in node with a stand-in for the audio thread.

import {Downsampler, FRAME_SAMPLES} from "./pcm.js"

// The AudioWorklet runs in the audio thread. It brings the microphone down
// to 16 kHz, collects frames of FRAME_SAMPLES and hands each to the page
// with its level. "flush" sends what is left as the last frame.
export const WORKLET = `
const Downsampler = (${Downsampler.toString()});
class JosephCapture extends AudioWorkletProcessor {
  constructor(options) {
    super();
    this.down = new Downsampler(options.processorOptions.sampleRate);
    this.buffer = new Int16Array(${FRAME_SAMPLES});
    this.filled = 0;
    this.sum = 0;
    this.count = 0;
    this.open = true;
    this.port.onmessage = event => {
      if (event.data !== "flush") return;
      this.send(true);
      this.open = false;
    };
  }
  send(last) {
    const samples = this.buffer.slice(0, this.filled);
    const level = this.count ? Math.min(1, Math.sqrt(this.sum / this.count) * 8) : 0;
    this.port.postMessage({samples, level, last}, [samples.buffer]);
    this.filled = 0;
    this.sum = 0;
    this.count = 0;
  }
  process(inputs) {
    if (!this.open) return false;
    const input = inputs[0] && inputs[0][0];
    if (!input) return true;
    for (let i = 0; i < input.length; i++) { this.sum += input[i] * input[i]; this.count++; }
    const out = this.down.push(input);
    for (let i = 0; i < out.length; i++) {
      this.buffer[this.filled++] = out[i];
      if (this.filled === ${FRAME_SAMPLES}) this.send(false);
    }
    return true;
  }
}
registerProcessor("joseph-capture", JosephCapture);
`
