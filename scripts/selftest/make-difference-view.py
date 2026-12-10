#!/usr/bin/env python3
"""Test media for the difference view (0.17.0), in /tmp/tape-diffview/.

  masters/
    Same Span 01 Master.wav       60 s at 48 kHz
    Moved Part 02 Master.wav      55 s at 48 kHz
  versions/
    Same Span 01 Premaster.wav    48 kHz; bars 10 to 14 another song: differs from the master there
    Same Span 01 Clean.wav        44.1 kHz; the same bars changed the same way: the same span, so one finding
    Moved Part 02 Premaster.wav   48 kHz; bars 6 to 10 another song
Usage: python3 scripts/selftest/make-difference-view.py [folder]
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import bar_seconds, hard_chain, music, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-diffview"
for d in ("masters", "versions"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
rng = np.random.default_rng(1210)


def version(path, seconds, head, tail, seed, rate=48000, changed_bars=None):
    """In `changed_bars` (first, end) another song plays."""
    tp = np.arange(int(round((head + seconds + tail) * rate))) / rate
    body = (tp >= head) & (tp < head + seconds)
    x = np.zeros((2, len(tp)))
    t = tp[body] - head
    y = music(t, seed)
    if changed_bars:
        bar = bar_seconds(seed)
        inside = (t >= changed_bars[0] * bar) & (t < changed_bars[1] * bar)
        y[:, inside] = music(t[inside], seed + 500)
    x[:, body] = 0.5 * y
    write(f"{folder}/versions/{path}", x, rate)


def master(path, seconds, cut, seed, rate=48000):
    x, _ = hard_chain(0.5 * music(cut + np.arange(int((seconds - cut - 0.4) * rate)) / rate, seed), rate, rng)
    write(f"{folder}/masters/{path}", x, rate)


master("Same Span 01 Master.wav", 60.0, 0.3, 41)
version("Same Span 01 Premaster.wav", 60.0, 1.2, 1.5, 41, changed_bars=(10, 14))
version("Same Span 01 Clean.wav", 60.0, 0.8, 1.0, 41, rate=44100, changed_bars=(10, 14))
master("Moved Part 02 Master.wav", 55.0, 0.2, 42)
version("Moved Part 02 Premaster.wav", 55.0, 0.9, 1.0, 42, changed_bars=(6, 10))
print("written", folder)
