"""Long-running Kokoro text-to-speech helper for Clicky.

Loads the Kokoro model once, prints {"ready": true}, then reads one JSON request
per line from stdin: {"text": "...", "output_path": "/path/file.wav"}.
For each request it writes a 16-bit mono WAV file and prints exactly one JSON
line to stdout: {"ok": true} or {"ok": false, "error": "..."}.
Everything else (logs, library output) goes to stderr. Exits when stdin closes.

Run `python kokoro_speech_helper.py --self-check --model-path ... --voices-path ...`
to generate one short phrase and verify the model works.
"""

import argparse
import json
import os
import sys
import tempfile
import wave

import numpy
from kokoro_onnx import Kokoro

SELF_CHECK_PHRASE = "Hello, this is a Kokoro voice check."


def parse_arguments():
    argument_parser = argparse.ArgumentParser()
    argument_parser.add_argument("--model-path", required=True)
    argument_parser.add_argument("--voices-path", required=True)
    argument_parser.add_argument("--voice", default="af_heart")
    argument_parser.add_argument("--self-check", action="store_true")
    return argument_parser.parse_args()


def write_wav_file(output_path, samples, sample_rate):
    clipped_samples = numpy.clip(samples, -1.0, 1.0)
    sixteen_bit_samples = (clipped_samples * 32767).astype(numpy.int16)

    with wave.open(output_path, "wb") as wav_file:
        wav_file.setnchannels(1)
        wav_file.setsampwidth(2)
        wav_file.setframerate(sample_rate)
        wav_file.writeframes(sixteen_bit_samples.tobytes())


def generate_speech_file(kokoro, voice, text, output_path):
    samples, sample_rate = kokoro.create(text, voice=voice, speed=1.0, lang="en-us")
    write_wav_file(output_path, samples, sample_rate)


def handle_request_line(kokoro, voice, request_line):
    """Returns the reply dictionary for one request line. Never raises."""
    try:
        request = json.loads(request_line)
        text = request["text"]
        output_path = request["output_path"]
        generate_speech_file(kokoro, voice, text, output_path)
        return {"ok": True}
    except Exception as error:
        print(f"Request failed: {error!r}", file=sys.stderr, flush=True)
        return {"ok": False, "error": str(error) or repr(error)}


def write_reply_line(protocol_output, reply):
    protocol_output.write(json.dumps(reply) + "\n")
    protocol_output.flush()


def run_request_loop(kokoro, voice, protocol_output):
    write_reply_line(protocol_output, {"ready": True})

    for request_line in sys.stdin:
        if not request_line.strip():
            continue
        reply = handle_request_line(kokoro, voice, request_line)
        write_reply_line(protocol_output, reply)


def run_self_check(kokoro, voice):
    with tempfile.TemporaryDirectory() as temporary_directory:
        output_path = os.path.join(temporary_directory, "self-check.wav")
        generate_speech_file(kokoro, voice, SELF_CHECK_PHRASE, output_path)

        assert os.path.exists(output_path), "self-check WAV was not created"
        file_size_in_bytes = os.path.getsize(output_path)
        assert file_size_in_bytes > 0, "self-check WAV is empty"

        print(f"self-check passed: voice={voice} wav_bytes={file_size_in_bytes}")


def main():
    arguments = parse_arguments()

    # Library code may print to stdout; keep stdout reserved for protocol lines.
    protocol_output = sys.stdout
    sys.stdout = sys.stderr

    kokoro = Kokoro(arguments.model_path, arguments.voices_path)

    if arguments.self_check:
        sys.stdout = protocol_output
        run_self_check(kokoro, arguments.voice)
        return

    run_request_loop(kokoro, arguments.voice, protocol_output)


if __name__ == "__main__":
    main()
