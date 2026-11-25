#!/usr/bin/env python3
"""Test media for the Sequence self-tests: /tmp/tape-seq-01.wav to /tmp/tape-seq-12.wav.

Each file is a steady sine, so its level tells which track is heard:
track n sits at -(8 + 2n) dBFS (01 at -10, 12 at -32) and lasts 13 + n seconds (14 s to 25 s).
Track 05 is 44.1 kHz, track 09 is mono 16-bit; all others are 48 kHz stereo 24-bit.
For the checks (step 3) also /tmp/tape-seq-clip.wav (8 s at -3 dBFS, faded in, faded out over 0.5 s into
0.5 s of silence, with one place of six samples at full scale in the middle) and /tmp/tape-seq-cut.wav (8 s at -12 dBFS that stops at full level: a cut tail
and an abrupt end).
The sine period is a whole number of samples, so one period is built and repeated.
Usage: python3 scripts/selftest/make-sequence-media.py [folder]
"""
import math
import struct
import sys
import wave

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp"


def write(path, rate, channels, depth, seconds, dbfs, period):
    amp = 10 ** (dbfs / 20)
    full = (1 << (depth - 1)) - 1
    one = bytearray()
    for i in range(period):
        v = int(round(math.sin(2 * math.pi * i / period) * amp * full))
        sample = struct.pack("<i", v)[:depth // 8]
        one += sample * channels
    frames = int(rate * seconds)
    data = bytes(one) * (frames // period) + bytes(one[: (frames % period) * channels * depth // 8])
    with wave.open(path, "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(depth // 8)
        w.setframerate(rate)
        w.writeframes(data)


for n in range(1, 13):
    rate = 44100 if n == 5 else 48000
    channels, depth = (1, 16) if n == 9 else (2, 24)
    period = 100 if rate == 44100 else 120 - 4 * (n % 4)  # 441 Hz, or 400 to 444 Hz
    path = f"{folder}/tape-seq-{n:02d}.wav"
    write(path, rate, channels, depth, 13 + n, -(8 + 2 * n), period)
    print(f"{path}: {rate} Hz {channels} ch {depth}-bit {13 + n} s {-(8 + 2 * n)} dBFS")


def write_shaped(path, seconds, dbfs, fade_in, fade_out, clip_at=None, silence=0):
    rate, depth, full = 48000, 24, (1 << 23) - 1
    amp = 10 ** (dbfs / 20)
    frames = int(rate * seconds)
    end = frames - silence
    data = bytearray()
    for i in range(frames):
        g = 1.0
        if fade_in and i < fade_in:
            g = i / fade_in
        if fade_out and i >= end - fade_out:
            g = max(0.0, min(g, (end - 1 - i) / fade_out))
        v = int(round(math.sin(2 * math.pi * i / 120) * amp * g * full))
        if clip_at is not None and clip_at <= i < clip_at + 6:
            v = full
        data += struct.pack("<i", v)[:3] * 2
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(3)
        w.setframerate(rate)
        w.writeframes(bytes(data))
    print(f"{path}: 48000 Hz 2 ch 24-bit {seconds} s {dbfs} dBFS")


write_shaped(f"{folder}/tape-seq-clip.wav", 8, -3, 2400, 24000, clip_at=4 * 48000, silence=24000)
write_shaped(f"{folder}/tape-seq-cut.wav", 8, -12, 2400, 0)
