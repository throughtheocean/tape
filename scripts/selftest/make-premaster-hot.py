#!/usr/bin/env python3
"""Test media for the alignment under heavy limiting and long fades, in /tmp/tape-hot/. Every pair is the right one.

The pre-master is the music through the mix bus: a tilt EQ and a slow compressor (as in the hard chain, no clipping).
The master is the pre-master through a gentle tilt (+-1 dB), soft clipping (drive 1.5 to 10, harder for louder targets)
and the fast brick-wall limiter, driven to:

  Hot 9 01          -9 LUFS
  Hot 7 02          -7 LUFS
  Hot 6 03          -6 LUFS
  Hot 5 04          -5 LUFS
  Long Fade 05      -8 LUFS, then a 30 s fade out (straight in dB to -60) in the master's file, after the limiter
  Short 06          a 40 s track at -8 LUFS, with a 2 s fade in and a 6 s fade out after the limiter

Loudness is set with the meter in premaster_media.lufs (BS.1770, gated); Tape's measurement is printed by the test.
truth.json holds the offsets, the drive and the loudness read here.
Usage: python3 scripts/selftest/make-premaster-hot.py [folder]
"""
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import compress, limit_to, lufs, music, soft_clip, tilt, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-hot"
rate = 48000
for d in ("masters", "premasters"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
rng = np.random.default_rng(1126)
truth = {}


def premaster(seconds, seed):
    """The mix through the mix bus: tilt EQ and slow compressor, peaks at -3 dBFS."""
    t = np.arange(int(seconds * rate)) / rate
    x = 0.5 * music(t, seed)
    db = float(rng.choice([-1, 1]) * rng.uniform(2, 4) * 2)
    f0 = float(rng.uniform(600, 2000))
    thr, ratio = float(rng.uniform(-22, -16)), float(rng.uniform(3, 5))
    x = compress(tilt(x, rate, db, f0), rate, thr, ratio)
    x = x / np.max(np.abs(x)) * 10 ** (-3 / 20)
    return x, {"busTiltDB": round(db, 2), "busTiltHz": round(f0), "busThresholdDB": round(thr, 1), "busRatio": round(ratio, 2)}


CLIP = {-9: 1.5, -8: 2, -7: 3, -6: 6, -5: 10}


def master(x, target):
    """The mastering chain: a gentle tilt, soft clipping (harder for louder targets: a limiter alone leaves this music
    near -6.5 LUFS), then the limiter driven to `target` LUFS."""
    db = float(rng.uniform(-2, 2))
    y = tilt(x, rate, db, float(rng.uniform(800, 3000)))
    y = soft_clip(y / np.max(np.abs(y)) * 0.7, CLIP[target])
    y, drive, v = limit_to(y, rate, target)
    return y, {"masterTiltDB": round(db, 2), "softClipDrive": CLIP[target], "limiterDriveDB": round(drive, 2), "lufs": round(v, 2)}


def fade_out(n, seconds):
    """Straight in dB to -60 over the last `seconds`, then nothing."""
    g = np.ones(n)
    b = int(seconds * rate)
    v = np.arange(b)[::-1] / b
    g[n - b:] = np.where(v > 0, 10 ** (-60 * (1 - v) / 20), 0)
    return g


def pair(name, pre, m, head, cut, cut_end, **info):
    """The pre-master gets `head` s of silence before and 1.5 s after; the master starts `cut` s into the music and
    leaves `cut_end` s off its end."""
    p = np.concatenate([np.zeros((2, int(head * rate))), pre, np.zeros((2, int(1.5 * rate)))], axis=1)
    m = m[:, int(cut * rate):m.shape[1] - int(cut_end * rate)]
    write(f"{folder}/premasters/{name} Premaster.wav", p, rate)
    write(f"{folder}/masters/{name} Master.wav", m, rate)
    truth[f"{name} Master.wav"] = {"premaster": f"{name} Premaster.wav", "offset": head + cut,
                                   "masterSeconds": m.shape[1] / rate, **info}


for i, target in enumerate([-9, -7, -6, -5]):
    x, bus = premaster(rng.uniform(50, 62), 41 + i)
    m, chain = master(x, target)
    pair(f"Hot {-target} 0{i + 1}", x, m, float(rng.uniform(0.5, 2.5)), float(rng.uniform(0.1, 0.5)),
         float(rng.uniform(0, 0.4)), kind="hot", target=target, **bus, **chain)

x, bus = premaster(75, 45)
m, chain = master(x, -8)
m = m * fade_out(m.shape[1], 30)
pair("Long Fade 05", x, m, 1.6, 0.3, 0.0, kind="long fade", fadeOut=30.0, fadeOutCurve="straight in dB to -60",
     lufsAfterFade=round(lufs(m, rate), 2), **bus, **chain)

x, bus = premaster(40.5, 46)
m, chain = master(x, -8)
n = m.shape[1]
g = fade_out(n, 6)
a = int(2 * rate)
g[:a] *= np.arange(a) / a
m = m * g
pair("Short 06", x, m, 0.9, 0.25, 0.25, kind="short", fadeIn=2.0, fadeOut=6.0, **bus, **chain)

with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
for k, v in truth.items():
    print(k, json.dumps({a: (round(b, 4) if isinstance(b, float) else b) for a, b in v.items()}))
