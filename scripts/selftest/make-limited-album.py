#!/usr/bin/env python3
"""Six masters with pre-masters that all peak at -1.0 dBFS, as limited files do, for the limited check.

/tmp/tape-limited/masters/NN <Name> - Master.wav and /tmp/tape-limited/versions/NN <Name> premaster.wav, 48 kHz 24-bit
stereo, 40 s each. The pre-master is the master's music, louder and limited to -1.0 dBFS (a smooth signal, so its true
peak is within a few hundredths of a dB of that); the masters peak at different levels.
"""
import os
import wave

import numpy as np

ROOT = "/tmp/tape-limited"
NAMES = ["Alder", "Birch", "Cedar", "Dogwood", "Elm", "Fir"]
RATE = 48000
SECONDS = 40


def music(seed):
    rng = np.random.default_rng(seed)
    n = RATE * SECONDS
    noise = rng.standard_normal((n, 2))
    kernel = np.ones(48) / 48
    smooth = np.stack([np.convolve(noise[:, c], kernel, mode="same") for c in range(2)], axis=1)
    envelope = 0.3 + 0.7 * np.abs(np.sin(np.arange(n) / RATE * (0.7 + seed * 0.13)))[:, None]
    return smooth * envelope


def write(path, x):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    pcm = np.clip(np.round(x * (2 ** 23 - 1)), -(2 ** 23), 2 ** 23 - 1).astype(np.int32)
    raw = bytearray()
    flat = pcm.reshape(-1)
    b = np.empty((flat.size, 3), dtype=np.uint8)
    b[:, 0] = flat & 0xFF
    b[:, 1] = (flat >> 8) & 0xFF
    b[:, 2] = (flat >> 16) & 0xFF
    raw = b.tobytes()
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(3)
        w.setframerate(RATE)
        w.writeframes(raw)


def main():
    for i, name in enumerate(NAMES, 1):
        x = music(i)
        master = x / np.max(np.abs(x)) * 10 ** ((-3 - i * 0.7) / 20)
        loud = np.tanh(x / np.max(np.abs(x)) * 3)
        pre = loud / np.max(np.abs(loud)) * 10 ** (-1.0 / 20)
        write(f"{ROOT}/masters/{i:02d} {name} - Master.wav", master)
        write(f"{ROOT}/versions/{i:02d} {name} premaster.wav", pre)
    print(f"{len(NAMES)} masters and pre-masters in {ROOT}")


if __name__ == "__main__":
    main()
