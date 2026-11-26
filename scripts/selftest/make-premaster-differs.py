#!/usr/bin/env python3
"""Test media for what the difference check must not flag, in /tmp/tape-differs/. Every pair is the right one.

  Fade After 01     the master fades in its own file after the chain: 3 s in (linear), 10 s out (straight in dB to -60)
  Fade Before 02    the fades are applied before the chain, so the compressor bends them: 1.5 s in (S-curve), 6 s out
  Quiet Parts 03    both files: 8 s of digital silence, then 8 s of music 50 dB down; each file has its own hiss at
                    -90 dBFS throughout (not the same noise)
  Hot 04            a fast brick-wall limiter driven 24 dB, the master near -7 LUFS (no EQ, no compressor)

The masters 01 to 03 go through the hard chain. truth.json holds the offsets, the fades and the quiet parts.
Usage: python3 scripts/selftest/make-premaster-differs.py [folder]
"""
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import hard_chain, limiter, music, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-differs"
rate = 48000
for d in ("masters", "premasters"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
rng = np.random.default_rng(1125)
truth = {}


def song(seconds, seed, shape=None):
    """The pre-master's music (0.5 of full scale) on its own time line, `shape(t)` a gain over it."""
    t = np.arange(int(seconds * rate)) / rate
    x = 0.5 * music(t, seed)
    return x * shape(t) if shape else x


def pair(name, x_pre, x_master, head, cut, cut_end, **info):
    """The pre-master is the music with `head` s of silence before and 1.5 s after; the master starts `cut` s into the
    music and leaves `cut_end` s off its end."""
    pre = np.concatenate([np.zeros((2, int(head * rate))), x_pre, np.zeros((2, int(1.5 * rate)))], axis=1)
    m = x_master[:, int(cut * rate):x_master.shape[1] - int(cut_end * rate)]
    write(f"{folder}/premasters/{name} Premaster.wav", pre, rate)
    write(f"{folder}/masters/{name} Master.wav", m, rate)
    truth[f"{name} Master.wav"] = {"premaster": f"{name} Premaster.wav", "offset": head + cut,
                                   "masterSeconds": m.shape[1] / rate, **info}


def fades(n, fade_in, fade_out, curve_in="linear", curve_out="linear"):
    g = np.ones(n)
    a, b = int(fade_in * rate), int(fade_out * rate)
    u = np.arange(a) / a
    g[:a] = u if curve_in == "linear" else 0.5 - 0.5 * np.cos(np.pi * u)
    v = np.arange(b)[::-1] / b
    g[n - b:] = v if curve_out == "linear" else np.where(v > 0, 10 ** (-60 * (1 - v) / 20), 0)
    return g


# 01: fades in the master's file, after the chain.
seed, seconds = 31, 58.0
x = song(seconds, seed)
m, chain = hard_chain(x, rate, rng)
cut, cut_end = 0.4, 0.0
g = fades(m.shape[1] - int(cut * rate), 3.0, 10.0, curve_out="db")
m = m.copy()
m[:, int(cut * rate):] *= g
pair("Fade After 01", x, m, 1.7, cut, cut_end, fadeIn=3.0, fadeOut=10.0, fadeOutCurve="straight in dB to -60",
     applied="after the chain", **chain)

# 02: the same kind of fades, applied before the chain.
seed, seconds = 32, 52.0
x = song(seconds, seed)
cut = 0.25
faded = x.copy()
faded[:, int(cut * rate):] *= fades(x.shape[1] - int(cut * rate), 1.5, 6.0, curve_in="s")
m, chain = hard_chain(faded, rate, rng)
pair("Fade Before 02", x, m, 2.2, cut, 0.0, fadeIn=1.5, fadeInCurve="S-curve", fadeOut=6.0, applied="before the chain",
     **chain)

# 03: silence and near silence in both, each file with its own hiss.
seed, seconds = 33, 60.0


def quiet_shape(t):
    return np.where((t >= 20) & (t < 28), 0.0, np.where((t >= 34) & (t < 42), 10 ** (-50 / 20), 1.0))


x = song(seconds, seed, quiet_shape)
m, chain = hard_chain(x, rate, rng)
hiss = 10 ** (-90 / 20)
x_pre = x + hiss * np.random.default_rng(1).standard_normal(x.shape)
m = m + hiss * np.random.default_rng(2).standard_normal(m.shape)
pair("Quiet Parts 03", x_pre, m, 1.1, 0.3, 0.2, silence=[20, 28], fiftyDBDown=[34, 42], hissDBFS=-90, **chain)


# 04: a fast brick-wall limiter: 0.5 ms attack, 80 ms release, on the peak of 1 ms blocks, then the ceiling.
seed, seconds = 34, 56.0
x = song(seconds, seed)
drive = 24.0
m = limiter(x, rate, drive)
pair("Hot 04", x, m, 1.4, 0.35, 0.25, kind="hot", limiterDriveDB=drive, attackMs=0.5, releaseMs=80)

with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
for k, v in truth.items():
    print(k, json.dumps({a: (round(b, 4) if isinstance(b, float) else b) for a, b in v.items()}))
