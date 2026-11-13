#!/usr/bin/env python3
"""Synthesizes the chat sounds in assets/sounds from the parameters below.

Only the standard library is used and nothing is random, so the same
parameters always give byte-identical 24 kHz 16-bit mono WAV files, which
test/tool/chat_sounds_test.dart compares with the shipped ones.

    python3 tool/chat_sounds.py [OUT_DIR]
"""

import math
import struct
import sys
import wave
from pathlib import Path

# The bubbles stay below 4 kHz, far under what this rate carries.
RATE = 24_000
PEAK = 10 ** (-6 / 20)  # -6 dBFS; loudness itself is left to the system volume
NOTE_RELEASE_S = 0.012
# Some outputs wake their amplifier on the first samples and click if those
# are already loud, so every file starts quietly.
LEAD_IN_S = 0.02


def tone(freq_start, freq_end, partials, duration, attack, decay, start=0.0):
    """A note whose pitch glides exponentially from freq_start to freq_end.

    partials is a list of (frequency ratio, amplitude, decay multiplier);
    each partial decays exponentially with time constant decay / multiplier.
    """
    return dict(
        f0=freq_start,
        f1=freq_end,
        partials=partials,
        duration=duration,
        attack=attack,
        decay=decay,
        start=start,
    )


def render(notes):
    lead_in = int(LEAD_IN_S * RATE)
    length = max(int(n["start"] * RATE) + int(n["duration"] * RATE) for n in notes)
    samples = [0.0] * (lead_in + length)
    for note in notes:
        offset = lead_in + int(note["start"] * RATE)
        count = int(note["duration"] * RATE)
        ratio = note["f1"] / note["f0"]
        release = NOTE_RELEASE_S * RATE
        phases = [0.0] * len(note["partials"])
        for i in range(count):
            t = i / RATE
            freq = note["f0"] * ratio ** (t / note["duration"])
            # A raised-cosine rise has no corner for a speaker to click on.
            rise = min(1.0, t / note["attack"])
            envelope = min(0.5 - 0.5 * math.cos(math.pi * rise), (count - i) / release)
            value = 0.0
            for k, (multiple, amplitude, damping) in enumerate(note["partials"]):
                phases[k] += 2 * math.pi * freq * multiple / RATE
                value += (
                    amplitude
                    * math.exp(-t * damping / note["decay"])
                    * math.sin(phases[k])
                )
            samples[offset + i] += envelope * value
    scale = PEAK / max(abs(s) for s in samples)
    return [s * scale for s in samples]


def write_wav(path, samples):
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1)
        out.setsampwidth(2)
        out.setframerate(RATE)
        out.writeframes(
            b"".join(struct.pack("<h", round(s * 32767)) for s in samples)
        )


BUBBLE = [(1.0, 1.0, 1.0), (2.0, 0.12, 4.0)]

SOUNDS = {
    "chat_send": [tone(600, 1800, BUBBLE, 0.07, 0.006, 0.020)],
    "chat_receive": [tone(480, 1250, BUBBLE, 0.085, 0.006, 0.024)],
}


def main():
    default = Path(__file__).resolve().parent.parent / "assets" / "sounds"
    out_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else default
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, notes in SOUNDS.items():
        samples = render(notes)
        path = out_dir / f"{name}.wav"
        write_wav(path, samples)
        print(f"{path.name}\t{len(samples) / RATE * 1000:.0f} ms")


if __name__ == "__main__":
    main()
