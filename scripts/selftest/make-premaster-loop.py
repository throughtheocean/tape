#!/usr/bin/env python3
"""Test media for loop-based music, in /tmp/tape-loop/: every bar identical, no fills, no level changes. Inside the
music every shift by whole bars looks the same; only the edges tell where the master sits.

The loop: one bar at 120 BPM (2 s) of kick, hats, a four-note bass line and a chord, repeated. The pre-master is the
loop through the mix bus (tilt EQ, slow compressor); the master is the pre-master through soft clipping and the fast
brick-wall limiter, driven to about -7 LUFS, cut tighter than the music.

  Loop 01           2 minutes. Pre-master: 2.3 s of silence before the music, 3.1 s after. The master starts 0.25 s
                    into the music and ends 0.15 s before its end: both edges are evidence.
  Loop Fade Out 02  as 01, but the master fades out over its last 8 s (straight in dB to -60): the head is the
                    evidence, the tail is the master's own fade.
  Loop Both Fades 03 as 01, but the master fades in over 4 s and out over 8 s, and the pre-master's music runs on past
                    both ends of the master (no silence near the master's edges): no edge is evidence, two positions
                    a bar apart fit equally. This is the close call.

truth.json holds the offsets.
Usage: python3 scripts/selftest/make-premaster-loop.py [folder]
"""
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import compress, limit_to, soft_clip, tilt, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-loop"
rate = 48000
for d in ("masters", "premasters"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
truth = {}
BPM = 120.0
BEAT = 60 / BPM
BAR = 4 * BEAT


def loop(seconds):
    """Identical bars from t = 0: the same kick, hats, bass line (four notes, one per beat) and chord in every bar."""
    t = np.arange(int(seconds * rate)) / rate
    out = np.zeros((2, len(t)))
    tau = np.mod(t, BEAT)
    out += 0.55 * np.sin(2 * np.pi * (45 * tau + 75 / 30 * (1 - np.exp(-30 * tau)))) * np.exp(-tau * 9)
    th = np.mod(t, BEAT / 2)
    noise = np.sin(t * 91234.567 + np.sin(t * 7345.1) * 50) * np.sin(t * 13771.3)
    hats = noise * np.exp(-th * 70)
    out[0] += 0.18 * hats
    out[1] += 0.10 * hats
    beat_in_bar = np.floor(np.mod(t, BAR) / BEAT).astype(int)
    root = 55 * 2 ** (np.array([0, 3, 5, 7])[beat_in_bar] / 12)
    out += 0.25 * np.sin(2 * np.pi * root * t) * (0.6 + 0.4 * np.exp(-tau * 4))
    pad = sum(np.sin(2 * np.pi * 220 * 2 ** (3 / 12) * k * t) for k in (1, 1.25, 1.5)) / 3
    out[0] += 0.08 * pad
    out[1] += 0.14 * pad
    return 0.5 * out


def chain(x):
    """Mix bus, then mastering: tilt and slow compressor for the pre-master; soft clipping and the limiter to -7 LUFS."""
    pre = compress(tilt(x, rate, 5.0, 1200), rate, -19, 3.5)
    pre = pre / np.max(np.abs(pre)) * 10 ** (-3 / 20)
    m = soft_clip(pre / np.max(np.abs(pre)) * 0.7, 3)
    m, drive, v = limit_to(m, rate, -7)
    return pre, m, {"limiterDriveDB": round(drive, 2), "lufs": round(v, 2)}


def fade(n, fade_in, fade_out):
    g = np.ones(n)
    a, b = int(fade_in * rate), int(fade_out * rate)
    if a:
        u = np.arange(a) / a
        g[:a] = np.where(u > 0, 10 ** (-60 * (1 - u) / 20), 0)
    if b:
        v = np.arange(b)[::-1] / b
        g[n - b:] = np.where(v > 0, 10 ** (-60 * (1 - v) / 20), 0)
    return g


def pair(name, seconds, head, tail, start, end, fade_in=0.0, fade_out=0.0, **info):
    """`seconds` of loop. The pre-master gets `head` s of silence before and `tail` after; the master is the music
    from `start` to `end` s, with its own fades."""
    pre, m, lim = chain(loop(seconds))
    p = np.concatenate([np.zeros((2, int(head * rate))), pre, np.zeros((2, int(tail * rate)))], axis=1)
    m = m[:, int(start * rate):int(end * rate)]
    m = m * fade(m.shape[1], fade_in, fade_out)
    write(f"{folder}/premasters/{name} Premaster.wav", p, rate)
    write(f"{folder}/masters/{name} Master.wav", m, rate)
    truth[f"{name} Master.wav"] = {"premaster": f"{name} Premaster.wav", "offset": head + start,
                                   "masterSeconds": m.shape[1] / rate, "bar": BAR, "fadeIn": fade_in, "fadeOut": fade_out,
                                   **lim, **info}


pair("Loop 01", 120, 2.3, 3.1, 0.25, 120 - 0.15, kind="loop")
pair("Loop Fade Out 02", 120, 1.7, 2.6, 0.25, 120 - 0.15, fade_out=8.0, kind="loop, master fades out")
pair("Loop Both Fades 03", 130, 0.5, 0.5, 5.0, 125.0, fade_in=4.0, fade_out=8.0, kind="loop, close call")

with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
for k, v in truth.items():
    print(k, json.dumps({a: (round(b, 4) if isinstance(b, float) else b) for a, b in v.items()}))
