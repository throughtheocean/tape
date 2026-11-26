#!/usr/bin/env python3
"""The plain test tones several self-tests import, written again after /tmp was cleared (a restart empties it):

  /tmp/tape-m6-a.wav  6 s stereo 1 kHz sine at -6 dBFS, 48 kHz 24-bit
  /tmp/tape-m6-b.wav  3 s mono 440 Hz sine at -12 dBFS, 48 kHz 24-bit
  /tmp/tape-m3.wav    6 s stereo 220 Hz sine at -6 dBFS, 48 kHz 24-bit
"""
import wave
import numpy as np

RATE = 48000


def write(path, seconds, freq, db, channels):
    t = np.arange(int(seconds * RATE)) / RATE
    x = 10 ** (db / 20) * np.sin(2 * np.pi * freq * t)
    ints = np.round(x * (2 ** 23 - 1)).astype(np.int32)
    frames = np.repeat(ints[:, None], channels, axis=1).reshape(-1)
    raw = np.zeros((frames.size, 3), dtype=np.uint8)
    raw[:, 0] = frames & 0xFF
    raw[:, 1] = (frames >> 8) & 0xFF
    raw[:, 2] = (frames >> 16) & 0xFF
    with wave.open(path, "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(3)
        w.setframerate(RATE)
        w.writeframes(raw.tobytes())


write("/tmp/tape-m6-a.wav", 6, 1000, -6, 2)
write("/tmp/tape-m6-b.wav", 3, 440, -12, 1)
write("/tmp/tape-m3.wav", 6, 220, -6, 2)
print("wrote /tmp/tape-m6-a.wav, /tmp/tape-m6-b.wav, /tmp/tape-m3.wav")
