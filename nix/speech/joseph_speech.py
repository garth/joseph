# SPDX-License-Identifier: GPL-3.0-or-later
#
# This one file is under the GNU General Public License, version 3 or
# later, and not under the licence of the rest of the repository: it
# imports Piper, which is under that licence too. Its text is in COPYING
# beside this file. The Joseph server is another program, which talks to
# this one over HTTP. See NOTICE.
"""joseph-speech: reads a piece of text in a voice of the machine's own.

The server (Joseph.Speech) posts each piece of a reply that is to be read
aloud, and gets back the sound. The voices are Piper's
(https://github.com/OHF-Voice/piper1-gpl), ONNX files run on the CPU.

    POST /speak?voice=NAME  body: the text, UTF-8, MAX_CHARS at most
                            answer: audio/wav, 16-bit mono
                            413 if it is too long to say, 503 if others
                            were being served for too long
    GET  /health            answer: {"ok": true}

It listens on loopback, keeps nothing and logs nothing of what it is
sent: no request is written to the journal, only a failure's kind. The
text goes to Piper inside this process, never to a shell, a command line
or a file.

Piper makes the sound of a sentence in one go, and the memory that takes
grows with the length of the sound and is not given back. A list is one
sentence, and a short one of numbers takes long to say, so the limits are
on the sounds (phonemes) Piper finds in the text, not on its letters: a
sentence of more than SOUNDS_AT_ONCE is made in parts, and a text of more
than MOST_SOUNDS is refused.

`python3 joseph_speech.py --self-test` checks the parts that need no
voice.
"""

import argparse
import io
import json
import logging
import re
import select
import socket
import sys
import threading
import time
import wave
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

# The most one request may ask for. The server sends less at a time.
MAX_CHARS = 1000
MAX_BODY = MAX_CHARS * 4

# How many sounds Piper is given at once, about ten seconds of speech.
# With the default voice the service then stays well under the unit's
# MemoryMax (nix/module.nix has the figures).
SOUNDS_AT_ONCE = 200

# The most sounds in one request, and the most bytes of speech, which are
# about two minutes. The page's pieces have 280 characters at most. A list
# of numbers that long is some 1,600 sounds, and what is refused is mostly
# in scripts the voice cannot read, which it spells out. Joseph.Speech and
# the Android app (Player.kt) take a little more than MOST_BYTES.
MOST_SOUNDS = 2000
MOST_BYTES = 5_500_000

# How long a request may take, in seconds: to arrive, and then to be
# answered, waiting for others included. The server waits 15 seconds.
ARRIVE_SECONDS = 5
ANSWER_SECONDS = 13

# How many callers are served at once. The server sends four at most.
MAX_CONNECTIONS = 16

# The quiet after each sentence. Piper leaves some of its own at both ends
# of a sentence, a different amount each time and up to a quarter of a
# second, which `trimmed` takes off: it would delay the first sound, and
# add to the pauses.
PAUSE_SECONDS = 0.35

# The quiet where a long sentence was parted, by the sound before it. At a
# space there is none but what `trimmed` leaves.
PART_PAUSES = {",": 0.12, ";": 0.2, ":": 0.2}

# A sample below this is quiet (of 32,767), and how much of the quiet is
# left before and after the words, so that no soft sound is cut.
QUIET = 60
KEEP_BEFORE_SECONDS = 0.04
KEEP_AFTER_SECONDS = 0.06


# How loud speech is made: the average of its louder moments, of 32,767.
# It comes to about -16 LUFS, which is usual for a podcast. Piper leaves each
# sentence as loud as its one loudest sample allows, so that one came out up
# to 8 dB louder than the next. No sentence is raised by more than MOST_GAIN.
LOUDNESS = 6400
MOST_GAIN = 4.0

# What the peaks are held to, and how many seconds before a peak the sound
# starts to go down for it.
CEILING = 31000
AHEAD_SECONDS = 0.004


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


def levelled(samples, rate):
    """The 16-bit samples at LOUDNESS. Peaks that would then pass CEILING
    are turned down smoothly, with the few milliseconds around them."""
    import numpy

    frame = max(1, rate // 20)
    if samples.size < frame:
        return samples
    sound = samples.astype(numpy.float32)
    power = numpy.square(sound[: sound.size // frame * frame]).reshape(-1, frame).mean(axis=1)
    # The pauses between words are not counted: 20 dB below the loudest moment.
    loudness = float(numpy.sqrt(power[power >= power.max() / 100].mean()))
    if loudness < 1:
        return samples
    sound *= min(LOUDNESS / loudness, MOST_GAIN)
    # The turning down each moment needs, spread to the moments around it
    # and then averaged over as many, so that it is at its full by the peak.
    ahead = max(1, int(rate * AHEAD_SECONDS))
    needed = numpy.minimum(1, CEILING / numpy.maximum(numpy.abs(sound), 1))
    needed = numpy.pad(needed, 2 * ahead, constant_values=1)
    windows = numpy.lib.stride_tricks.sliding_window_view(needed, 2 * ahead + 1)
    lowest = windows.min(axis=1)
    total = numpy.concatenate(([0.0], numpy.cumsum(lowest, dtype=numpy.float64)))
    gain = (total[2 * ahead + 1 :] - total[: -2 * ahead - 1]) / (2 * ahead + 1)
    return numpy.clip(sound * gain, -32767, 32767).astype(numpy.int16)


def parts(sounds, most=SOUNDS_AT_ONCE):
    """A sentence's sounds in parts of at most `most`: parted after a
    comma or the like where there is one in the second half, else at a
    space, and as a last resort anywhere."""
    found = []
    while len(sounds) > most:
        half = most // 2
        for ends in (PART_PAUSES, " "):
            at = next((i for i in range(most, half, -1) if sounds[i - 1] in ends), None)
            if at:
                break
        at = at or most
        found.append(sounds[:at])
        sounds = sounds[at:]
    return [*found, sounds] if sounds else found


class TooLong(Exception):
    """The text takes too long to say."""


class Busy(Exception):
    """Other requests took all the time this one had."""


class Gone(Exception):
    """The caller has gone away."""


def wav(sound, rate):
    out = io.BytesIO()
    with wave.open(out, "wb") as file:
        file.setnchannels(1)
        file.setsampwidth(2)
        file.setframerate(rate)
        file.writeframes(sound)
    return out.getvalue()


# espeak-ng, which finds the sounds, keeps its state for the whole process.
ESPEAK = threading.Lock()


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

    def speak(self, text, gone=lambda: False, seconds=ANSWER_SECONDS):
        """The text read out, as a WAV file, or None if it holds nothing to
        read. The work stops once `gone` says that nobody waits for it, or
        when it has taken `seconds`."""
        asked = time.monotonic()
        with ESPEAK:
            sentences = self.piper.phonemize(plain(text))
        if sum(map(len, sentences)) > MOST_SOUNDS:
            raise TooLong
        if not self.lock.acquire(timeout=seconds):
            raise Busy
        try:
            waited = time.monotonic() - asked
            return self.read(sentences, gone, asked + seconds)
        except TimeoutError:
            # Not its own fault if it stood in line for most of the time.
            if waited > seconds / 2:
                raise Busy from None
            raise
        finally:
            self.lock.release()

    def read(self, sentences, gone, until):
        sound = bytearray()
        for sentence in sentences:
            pieces = parts(sentence)
            for number, part in enumerate(pieces, 1):
                if gone():
                    raise Gone
                if time.monotonic() > until:
                    raise TimeoutError
                samples = self.make(part)
                if samples.size == 0:
                    continue
                pause = PAUSE_SECONDS if number == len(pieces) else PART_PAUSES.get(part[-1], 0)
                sound += samples.tobytes() + b"\0\0" * int(self.rate * pause)
                if len(sound) > MOST_BYTES:
                    raise TooLong
        return wav(sound, self.rate) if sound else None

    def make(self, sounds):
        """The 16-bit samples of these sounds."""
        import numpy

        audio = numpy.atleast_1d(self.piper.phoneme_ids_to_audio(self.piper.phonemes_to_ids(sounds)))
        loudest = numpy.max(numpy.abs(audio), initial=0)
        if loudest < 1e-8:
            return numpy.zeros(0, dtype=numpy.int16)
        return levelled(trimmed((audio / loudest * 32767).astype(numpy.int16), self.rate), self.rate)


class Patient(io.RawIOBase):
    """What a caller sends, until a time set for the whole request: a
    limit on each read would let one that sends a byte now and then hold
    its place for ever."""

    def __init__(self, connection):
        self.connection = connection
        self.wait()

    def wait(self):
        self.until = time.monotonic() + ARRIVE_SECONDS

    def readable(self):
        return True

    def readinto(self, buffer):
        left = self.until - time.monotonic()
        if left <= 0:
            raise TimeoutError
        self.connection.settimeout(left)
        return self.connection.recv_into(buffer)


def handler(voices):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        # A caller that is slow to send its request is let go.
        def setup(self):
            super().setup()
            self.patient = Patient(self.connection)
            self.rfile = io.BufferedReader(self.patient)

        def handle_one_request(self):
            self.patient.wait()
            super().handle_one_request()

        def gone(self):
            if not select.select([self.connection], [], [], 0)[0]:
                return False
            try:
                return self.connection.recv(1, socket.MSG_PEEK) == b""
            except OSError:
                return True

        # Nothing of a request goes to the journal.
        def log_message(self, format, *args):
            pass

        def send(self, status, kind, data):
            self.connection.settimeout(ARRIVE_SECONDS)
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
                sound = voice.speak(text, self.gone)
            except TooLong:
                return self.answer(413, {"error": "too_long"})
            except Busy:
                return self.answer(503, {"error": "busy"})
            except Gone:
                self.close_connection = True
                return None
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
    # As many may come at once; with Python's 5 the rest would wait a second.
    request_queue_size = MAX_CONNECTIONS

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
    # Two sentences, one of them with a single loud moment, end up as loud
    # as each other, with no peak past the ceiling and nothing turned round.
    tone = numpy.sin(numpy.arange(22050) * 0.06)
    even, spiked = tone * 32000, tone * 3000
    spiked[11000:11020] *= 10
    for given in [even, spiked]:
        given = given.astype(numpy.int16)
        got = levelled(given, 22050)
        assert got.size == given.size and abs(int(numpy.abs(got).max())) <= CEILING + 1
        assert abs(numpy.sqrt(numpy.square(got[:9000].astype(float)).mean()) / LOUDNESS - 1) < 0.1
        assert (got.astype(int) * given >= 0).all()
    assert numpy.abs(levelled((tone * 100).astype(numpy.int16), 22050)).max() <= 100 * MOST_GAIN
    assert levelled(said[:0], 22050).size == 0 and not levelled(numpy.zeros(5000, numpy.int16), 22050).any()
    # A long sentence is parted at its last comma, then at a space, and
    # nothing of it is lost.
    listed = list("ab, cd ef, gh ij kl")
    assert ["".join(part) for part in parts(listed, 12)] == ["ab, cd ef,", " gh ij kl"]
    assert ["".join(part) for part in parts(list("ab cd ef gh"), 8)] == ["ab cd ", "ef gh"]
    assert [len(part) for part in parts(["a"] * 25, 10)] == [10, 10, 5]
    assert parts(["a"] * 10, 10) == [["a"] * 10] and parts([], 10) == []
    # Piper would name a sound that a voice does not have.
    logging.getLogger("piper.phoneme_ids").warning("a sound of the text")
    assert named("a=/x/y=z.onnx") == ("a", "/x/y=z.onnx")
    print("ok")


def quiet():
    """Keeps Piper from logging: some of its lines hold a part of the text."""
    logging.getLogger("piper").setLevel(logging.CRITICAL + 1)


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
    quiet()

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
