#!/usr/bin/env python3
"""Looks for a gap in a recorded take around given moments.

Usage: check-take.py <take> <frame> [<frame> ...]

The take is converted to 32 bit float (afconvert). For the whole file and for one second either side of each frame it
reports the level (so silence would show the check means nothing) and the longest run of samples that are exactly 0 in
every channel; a dropout written as silence shows as such a run. Missing frames do not show here; recstate in the log
compares the frames the take grew by with the time that passed.
"""
import array
import math
import os
import subprocess
import sys
import tempfile
import wave


def read_float(path):
    out = tempfile.mktemp(suffix=".wav")
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEF32", path, out], check=True)
    try:
        with open(out, "rb") as f:
            data = f.read()
    finally:
        os.remove(out)
    # Walk the RIFF chunks for fmt and data (afconvert may write extensible headers).
    pos, channels, rate, samples = 12, 1, 48000, None
    while pos + 8 <= len(data):
        cid, size = data[pos:pos + 4], int.from_bytes(data[pos + 4:pos + 8], "little")
        body = data[pos + 8:pos + 8 + size]
        if cid == b"fmt ":
            channels = int.from_bytes(body[2:4], "little")
            rate = int.from_bytes(body[4:8], "little")
        elif cid == b"data":
            samples = array.array("f")
            samples.frombytes(body[:len(body) - len(body) % 4])
        pos += 8 + size + (size & 1)
    return samples, channels, rate


def describe(samples, channels, start, end):
    start, end = max(0, start), min(len(samples) // channels, end)
    longest = run = 0
    total = 0.0
    for i in range(start, end):
        frame = samples[i * channels:(i + 1) * channels]
        total += sum(v * v for v in frame)
        if all(v == 0 for v in frame):
            run += 1
            longest = max(longest, run)
        else:
            run = 0
    n = max(1, (end - start) * channels)
    rms = math.sqrt(total / n)
    db = 20 * math.log10(rms) if rms > 0 else -math.inf
    return f"frames {start}..{end}: level {db:.1f} dBFS, longest run of exact zeros {longest} frames"


samples, channels, rate = read_float(sys.argv[1])
frames = len(samples) // channels
print(f"take {os.path.basename(sys.argv[1])}: {frames} frames, {channels} ch, {rate} Hz")
print("whole take: " + describe(samples, channels, 0, frames))
for arg in sys.argv[2:]:
    at = int(arg)
    print(f"around {at}: " + describe(samples, channels, at - rate, at + rate))
