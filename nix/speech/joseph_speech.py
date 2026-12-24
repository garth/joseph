# SPDX-License-Identifier: GPL-3.0-or-later
#
# This one file is under the GNU General Public License, version 3 or
# later, and not under the licence of the rest of the repository: it
# imports Piper, which is GPL-3.0. The Joseph server is another program,
# which talks to this one over HTTP. See NOTICE.
"""joseph-speech: reads a piece of text in a voice of the machine's own.

The server (Joseph.Speech) posts each piece of a reply that is to be read
aloud, and gets back the sound. The voices are Piper's
(https://github.com/OHF-Voice/piper1-gpl), ONNX files run on the CPU.

    POST /speak?voice=NAME  body: the text, UTF-8, MAX_CHARS at most
                            answer: audio/wav, 16-bit mono
    GET  /health            answer: {"ok": true}

It listens on loopback, keeps nothing and logs nothing of what it is
sent: no request is written to the journal, only a failure's kind. The
text goes to Piper inside this process, never to a shell, a command line
or a file. `python3 joseph_speech.py --self-test` checks the parts that
need no voice.
"""

import argparse
import io
import json
import re
import sys
import threading
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

# The most one request may ask for. The server sends less at a time.
MAX_CHARS = 1000
MAX_BODY = MAX_CHARS * 4

# How many callers are served at once. The server sends four at most.
MAX_CONNECTIONS = 16

# The quiet after each sentence. Piper leaves some of its own at both ends
# of a sentence, a different amount each time and up to a quarter of a
# second, which `trimmed` takes off: it would delay the first sound, and
# add to the pauses.
PAUSE_SECONDS = 0.35

# A sample below this is quiet (of 32,767), and how much of the quiet is
# left before and after the words, so that no soft sound is cut.
QUIET = 60
KEEP_BEFORE_SECONDS = 0.04
KEEP_AFTER_SECONDS = 0.06


def plain(text):
    """The text as Piper may read it: no control characters, and no `[[`,
    which Piper takes as the start of raw phonemes."""
    text = re.sub(r"[\x00-\x1f\x7f-\x9f]+", " ", text)
    return re.sub(r"\[(?=\[)", "[ ", text).strip()


def trimmed(samples, rate):
    """The 16-bit samples without the quiet at their ends."""
    import numpy

    loud = numpy.flatnonzero((samples > QUIET) | (samples < -QUIET))
    if loud.size == 0:
        return samples[:0]
    start = max(0, int(loud[0]) - int(rate * KEEP_BEFORE_SECONDS))
    return samples[start : int(loud[-1]) + 1 + int(rate * KEEP_AFTER_SECONDS)]


def wav(sound, rate):
    out = io.BytesIO()
    with wave.open(out, "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(2)
        file.setframerate(rate)
        file.writeframes(sound)
    return out.getvalue()


class Voice:
    """One Piper voice. One request runs at a time."""

    def __init__(self, path, threads):
        import onnxruntime
        from piper.config import PhonemeType, PiperConfig
        from piper.voice import PiperVoice

        with open(f"{path}.json", encoding="utf-8") as file:
            config = PiperConfig.from_dict(json.load(file))
        # The others need models that Piper would fetch.
        if config.phoneme_type != PhonemeType.ESPEAK:
            raise ValueError("only voices that use espeak phonemes can be read")
        # Piper's own loader leaves the number of threads to onnxruntime,
        # which takes every core.
        options = onnxruntime.SessionOptions()
        options.intra_op_num_threads = threads
        options.inter_op_num_threads = 1
        session = onnxruntime.InferenceSession(path, options, providers=["CPUExecutionProvider"])
        self.piper = PiperVoice(config=config, session=session)
        self.rate = config.sample_rate
        self.lock = threading.Lock()

    def speak(self, text):
        """The text read out, as a WAV file, or None if it holds nothing to read."""
        pause = b"\0\0" * int(self.rate * PAUSE_SECONDS)
        with self.lock:
            sentences = [trimmed(part.audio_int16_array, self.rate) for part in self.piper.synthesize(plain(text))]
        sound = b"".join(samples.tobytes() + pause for samples in sentences if samples.size)
        return wav(sound, self.rate) if sound else None


def handler(voices):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        # A caller that stops part of the way through a request is let go.
        timeout = 5

        # Nothing of a request goes to the journal.
        def log_message(self, format, *args):
            pass

        def send(self, status, kind, data):
            self.send_response(status)
            self.send_header("content-type", kind)
            self.send_header("content-length", str(len(data)))
            self.send_header("cache-control", "no-store")
            self.end_headers()
            self.wfile.write(data)

        def answer(self, status, body):
            self.send(status, "application/json", json.dumps(body).encode())

        def do_GET(self):
            if self.path == "/health":
                self.answer(200, {"ok": True})
            else:
                self.answer(404, {"error": "not_found"})

        def do_POST(self):
            address = urlsplit(self.path)
            if address.path != "/speak":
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
            voice = voices.get(parse_qs(address.query).get("voice", [""])[0])
            if voice is None:
                return self.answer(404, {"error": "no_such_voice"})
            try:
                text = body.decode()
            except UnicodeDecodeError:
                return self.answer(400, {"error": "not_text"})
            if len(text) > MAX_CHARS:
                return self.answer(413, {"error": "too_long"})
            try:
                sound = voice.speak(text)
            except Exception as error:  # the kind only: never the text
                print(f"speech failed: {type(error).__name__}", file=sys.stderr, flush=True)
                return self.answer(500, {"error": "failed"})
            if sound is None:
                return self.answer(400, {"error": "nothing_to_read"})
            self.send(200, "audio/wav", sound)

    return Handler


class Server(ThreadingHTTPServer):
    """A thread for each connection, up to MAX_CONNECTIONS. One more is
    closed at once, so that nothing on this machine can fill the service
    with threads."""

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
    import numpy

    assert plain("one\ntwo\x00\x1b[31m") == "one two [31m", plain("one\ntwo\x00\x1b[31m")
    for text in ["[[ a ]]", "[[[a]]]", "x [[[[ y"]:
        assert "[[" not in plain(text), plain(text)
    assert plain(" list[0] ") == "list[0]"
    made = wave.open(io.BytesIO(wav(b"\x01\x00\x02\x00", 22050)))
    assert (made.getnchannels(), made.getsampwidth(), made.getframerate(), made.getnframes()) == (1, 2, 22050, 2)
    said = numpy.array([5] * 5000 + [-32768, 900] + [-5] * 5000, dtype=numpy.int16)
    assert trimmed(said, 1000).tolist() == [5] * 40 + [-32768, 900] + [-5] * 60
    assert trimmed(said[4990:5010], 1000).tolist() == said[4990:5010].tolist()
    assert trimmed(said[:9], 1000).size == 0
    assert named("a=/x/y=z.onnx") == ("a", "/x/y=z.onnx")
    print("ok")


def named(value):
    name, found, path = value.partition("=")
    if not (found and name and path):
        raise argparse.ArgumentTypeError("give a voice as NAME=PATH")
    return name, path


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument(
        "--voice",
        action="append",
        default=[],
        type=named,
        metavar="NAME=PATH",
        help="a voice's name and its ONNX file, which has its .json beside it; once for each voice",
    )
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8785)
    parser.add_argument("--threads", type=int, default=4)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()
    if not args.voice:
        parser.error("--voice is required")

    voices = {name: Voice(path, args.threads) for name, path in args.voice}
    # One pass each before the first request needs it.
    for voice in voices.values():
        voice.speak("Ready.")
    server = Server((args.host, args.port), handler(voices))
    print(f"joseph-speech listening on {args.host}:{args.port}", file=sys.stderr, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
