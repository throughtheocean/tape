#!/usr/bin/env python3
"""Test media for the Sequence row's status lines (0.16.1), in /tmp/tape-rowstatus/.

  masters/
    Two Faces 07 Rev Nov03 Master.wav                       60 s
    Other Side 08 Rev Nov03 Master.wav                      55 s
    Northern Line (Extended Club Version) 11 Rev Nov03 Final Master.wav   45 s, a long name for the TRACK column
  versions/
    Two Faces 07 Rev Nov03 Premaster.wav    bars 8 to 12 another song: differs in the middle
    Two Faces 07 Rev Nov03 Clean.wav        bar 24 on another song: differs to the end
    Other Side 08 Rev Nov03 Premaster.wav   bars 6 to 10 another song (confirmed in the self-test)
    Other Side 08 Rev Nov03 Clean.wav       the right one
Usage: python3 scripts/selftest/make-row-status.py [folder]
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import bar_seconds, hard_chain, music, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-rowstatus"
rate = 48000
for d in ("masters", "versions"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
rng = np.random.default_rng(1203)


def version(path, seconds, head, tail, seed, changed_bars=None):
    """In `changed_bars` (first, end) another song plays: the check finds that part different from the master."""
    tp = np.arange(int(round((head + seconds + tail) * rate))) / rate
    body = (tp >= head) & (tp < head + seconds)
    x = np.zeros((2, len(tp)))
    t = tp[body] - head
    y = music(t, seed)
    if changed_bars:
        bar = bar_seconds(seed)
        inside = (t >= changed_bars[0] * bar) & (t < changed_bars[1] * bar)
        y[:, inside] = music(t[inside], seed + 500)[:, :]
    x[:, body] = 0.5 * y
    write(f"{folder}/versions/{path}", x, rate)


def master(path, seconds, cut, seed):
    x, _ = hard_chain(0.5 * music(cut + np.arange(int((seconds - cut - 0.4) * rate)) / rate, seed), rate, rng)
    write(f"{folder}/masters/{path}", x, rate)


master("Two Faces 07 Rev Nov03 Master.wav", 60.0, 0.3, 31)
version("Two Faces 07 Rev Nov03 Premaster.wav", 60.0, 1.1, 1.5, 31, changed_bars=(8, 12))
version("Two Faces 07 Rev Nov03 Clean.wav", 60.0, 0.7, 1.2, 31, changed_bars=(24, 400))
master("Other Side 08 Rev Nov03 Master.wav", 55.0, 0.2, 32)
version("Other Side 08 Rev Nov03 Premaster.wav", 55.0, 0.9, 1.0, 32, changed_bars=(6, 10))
version("Other Side 08 Rev Nov03 Clean.wav", 55.0, 1.4, 0.8, 32)
master("Northern Line (Extended Club Version) 11 Rev Nov03 Final Master.wav", 45.0, 0.25, 33)
print("written", folder)
