"""joseph-voice: says whether a speaker has finished, from the sound alone.

The server (Joseph.Dictation.Turn) posts the last seconds of a dictation
here when the page has heard a short quiet, and gets back the
probability that the speaker has finished what they were saying. The
model is Pipecat's Smart Turn (BSD 2-Clause): Whisper Tiny's encoder
with a small head, as an ONNX file, run on the CPU.

    POST /turn    body: 16 kHz mono 16-bit little-endian PCM, the last
                  eight seconds at most
                  answer: {"probability": 0.93}
    GET  /health  answer: {"ok": true}

It listens on loopback, keeps nothing and logs nothing of what it is
sent: no request is written to the journal, only a failure's kind.

The features are Whisper's log-mel spectrogram, written out in numpy as
transformers' WhisperFeatureExtractor(chunk_length=8) makes them, so
that the unit needs numpy and onnxruntime and nothing else.
`python3 joseph_voice.py --self-test` checks them against fixed values.
"""

import argparse
import json
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import numpy as np

RATE = 16000
SECONDS = 8
N_FFT = 400
HOP = 160
N_MELS = 80

# Eight seconds of 16-bit audio. The server sends no more than that.
MAX_BODY = RATE * SECONDS * 2

# How many callers are served at once. The Joseph server asks about one
# pause at a time for each dictation.
MAX_CONNECTIONS = 16


def _hz_to_mel(hz):
    hz = np.asarray(hz, dtype=np.float64)
    return np.where(
        hz < 1000.0,
        3.0 * hz / 200.0,
        15.0 + np.log(np.maximum(hz, 1e-10) / 1000.0) * (27.0 / np.log(6.4)),
    )


def _mel_to_hz(mel):
    mel = np.asarray(mel, dtype=np.float64)
    return np.where(
        mel < 15.0,
        200.0 * mel / 3.0,
        1000.0 * np.exp((mel - 15.0) * (np.log(6.4) / 27.0)),
    )


def mel_filters():
    """Whisper's 80 triangular filters (Slaney's scale and norm)."""
    bins = N_FFT // 2 + 1
    fft_freqs = np.linspace(0, RATE / 2, bins)
    points = _mel_to_hz(np.linspace(_hz_to_mel(0.0), _hz_to_mel(RATE / 2), N_MELS + 2))
    diff = np.diff(points)
    slopes = points[None, :] - fft_freqs[:, None]
    down = -slopes[:, :-2] / diff[:-1]
    up = slopes[:, 2:] / diff[1:]
    filters = np.maximum(0.0, np.minimum(down, up))
    filters *= (2.0 / (points[2:] - points[:-2]))[None, :]
    return filters


_FILTERS = mel_filters()
_WINDOW = 0.5 - 0.5 * np.cos(2.0 * np.pi * np.arange(N_FFT) / N_FFT)


def last_seconds(audio):
    """The last eight seconds, with silence before them when there is less."""
    size = RATE * SECONDS
    audio = np.asarray(audio, dtype=np.float32)
    if len(audio) >= size:
        return audio[-size:]
    return np.concatenate([np.zeros(size - len(audio), np.float32), audio])


def features(audio):
    """The model's input, (1, 80, 800) float32, from audio in [-1, 1]."""
    x = last_seconds(audio).astype(np.float64)
    x = (x - x.mean()) / np.sqrt(x.var() + 1e-7)
    x = np.pad(x, (N_FFT // 2, N_FFT // 2), mode="reflect")
    frames = np.lib.stride_tricks.sliding_window_view(x, N_FFT)[::HOP]
    power = np.abs(np.fft.rfft(frames * _WINDOW, axis=1)) ** 2
    mel = np.maximum(power @ _FILTERS, 1e-10)
    log = np.log10(mel).T[:, :-1]
    log = np.maximum(log, log.max() - 8.0)
    return ((log + 4.0) / 4.0).astype(np.float32)[None]


def pcm(body):
    """16-bit little-endian PCM as float audio."""
    return np.frombuffer(body[: len(body) - len(body) % 2], dtype="<i2").astype(np.float32) / 32768.0


class Model:
    """The ONNX session. One request runs at a time."""

    def __init__(self, path, threads):
        import onnxruntime as ort

        options = ort.SessionOptions()
        options.intra_op_num_threads = threads
        options.inter_op_num_threads = 1
        options.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        self.session = ort.InferenceSession(path, options, providers=["CPUExecutionProvider"])
        self.name = self.session.get_inputs()[0].name
        self.lock = threading.Lock()

    def probability(self, audio):
        with self.lock:
            out = self.session.run(None, {self.name: features(audio)})
        return float(np.asarray(out[0]).reshape(-1)[0])


def handler(model):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        # A caller that stops part of the way through a request is let go.
        timeout = 5

        # Nothing of a request goes to the journal.
        def log_message(self, format, *args):
            pass

        def answer(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            if self.path == "/health":
                self.answer(200, {"ok": True})
            else:
                self.answer(404, {"error": "not_found"})

        def do_POST(self):
            if self.path != "/turn":
                self.close_connection = True
                return self.answer(404, {"error": "not_found"})
            try:
                length = int(self.headers.get("content-length", ""))
            except ValueError:
                self.close_connection = True
                return self.answer(411, {"error": "length_required"})
            if length < 0 or length > MAX_BODY:
                self.close_connection = True
                return self.answer(413, {"error": "too_long"})
            body = self.rfile.read(length)
            if len(body) < 2:
                return self.answer(400, {"error": "no_audio"})
            try:
                probability = model.probability(pcm(body))
            except Exception as error:  # the kind only: never the audio
                print(f"turn failed: {type(error).__name__}", file=sys.stderr, flush=True)
                return self.answer(500, {"error": "failed"})
            if not np.isfinite(probability):
                return self.answer(500, {"error": "failed"})
            self.answer(200, {"probability": min(1.0, max(0.0, probability))})

    return Handler


class Server(ThreadingHTTPServer):
    """A thread for each connection, up to MAX_CONNECTIONS. One more is
    closed at once, so that nothing on this machine can fill the service
    with threads and with bodies of a quarter of a megabyte each."""

    daemon_threads = True

    def __init__(self, *args):
        self.free = threading.BoundedSemaphore(MAX_CONNECTIONS)
        super().__init__(*args)

    # The kind only, and nothing for a caller that went away.
    def handle_error(self, request, client_address):
        error = sys.exc_info()[1]
        if not isinstance(error, (ConnectionError, TimeoutError)):
            print(f"request failed: {type(error).__name__}", file=sys.stderr, flush=True)

    def process_request(self, request, client_address):
        if not self.free.acquire(blocking=False):
            return self.shutdown_request(request)
        try:
            super().process_request(request, client_address)
        except BaseException:
            self.free.release()
            raise

    def process_request_thread(self, request, client_address):
        try:
            super().process_request_thread(request, client_address)
        finally:
            self.free.release()


def self_test():
    """The features of a fixed sound, against values taken from
    transformers' WhisperFeatureExtractor for the same sound."""
    n = np.arange(RATE * 3)
    sound = (0.2 * np.sin(2 * np.pi * 440 * n / RATE) * np.sin(n / 3000.0)).astype(np.float32)
    made = features(sound)
    assert made.shape == (1, N_MELS, 800), made.shape
    assert made.dtype == np.float32
    for (mel, frame), value in SELF_TEST.items():
        got = float(made[0, mel, frame])
        assert abs(got - value) < 1e-4, (mel, frame, got, value)
    assert abs(float(made.mean()) - SELF_TEST_MEAN) < 1e-4, float(made.mean())
    assert len(last_seconds(np.zeros(RATE * 20, np.float32))) == RATE * SECONDS
    assert pcm(b"\x00\x40\x00\xc0\x01").tolist() == [0.5, -0.5]
    print("ok")


# WhisperFeatureExtractor's values for self_test's sound (transformers 5.22.1).
SELF_TEST = {
    (0, 0): -0.152452,
    (9, 520): 1.539997,
    (11, 600): 1.802685,
    (12, 700): 1.690989,
    (60, 790): -0.152452,
}
SELF_TEST_MEAN = -0.109129


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--model", help="the Smart Turn ONNX file")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8784)
    parser.add_argument("--threads", type=int, default=2)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if not args.model:
        parser.error("--model is required")

    model = Model(args.model, args.threads)
    # One pass before the first request needs it.
    model.probability(np.zeros(RATE, np.float32))
    server = Server((args.host, args.port), handler(model))
    print(f"joseph-voice listening on {args.host}:{args.port}", file=sys.stderr, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
