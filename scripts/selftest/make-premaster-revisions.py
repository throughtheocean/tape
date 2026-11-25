#!/usr/bin/env python3
"""Test media for the wrong version of the right track, in /tmp/tape-revisions/, named the way Maik names files.

  masters/
    First Patch 09 Rev Sep26 Master.wav     revision 09
    Second Light 05 Rev Oct02 Master.wav    revision 05
    Long Way Home 03 Rev Oct10 Master.wav   a short edit: bars 16 to 24 of the song taken out
  premasters/
    First Patch 09 Rev Sep26 Premaster.wav  the right one
    First Patch 08 Rev Sep12 Premaster.wav  the revision before: hats 6 dB louder, bars 12 to 16 another bass and chord
    Second Light 04 Rev Sep20 Premaster.wav the only one for Second Light, the revision before: bass 5 dB louder,
                                            bars 8 to 12 changed
    Long Way Home 03 Rev Oct10 Premaster.wav the long version (with bars 16 to 24), same name and revision as the edit

All masters go through the hard chain (tilt EQ, slow compressor, soft clipping, ceiling). truth.json holds, per master,
where it really lies in each pre-master that holds its music, and for the edit where the cut is.
Usage: python3 scripts/selftest/make-premaster-revisions.py [folder]
"""
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import bar_seconds, hard_chain, music, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-revisions"
rate = 48000
for d in ("masters", "premasters"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
rng = np.random.default_rng(926)
truth = {}


def premaster(path, seconds, head, tail, **kw):
    seed = kw.pop("seed")
    tp = np.arange(int(round((head + seconds + tail) * rate))) / rate
    body = (tp >= head) & (tp < head + seconds)
    x = np.zeros((2, len(tp)))
    x[:, body] = 0.5 * music(tp[body] - head, seed, **kw)
    write(f"{folder}/premasters/{path}", x, rate)


def master(path, times, seed):
    x, chain = hard_chain(0.5 * music(times, seed), rate, rng)
    write(f"{folder}/masters/{path}", x, rate)
    return chain


# First Patch: revision 09 with its own pre-master, and revision 08's pre-master next to it.
seed, seconds = 21, 60.0
head9, head8, cut = 1.25, 0.8, 0.3
premaster("First Patch 09 Rev Sep26 Premaster.wav", seconds, head9, 1.5, seed=seed)
premaster("First Patch 08 Rev Sep12 Premaster.wav", seconds, head8, 1.0, seed=seed, hats_gain=2.0, changed_bars=(12, 16))
chain = master("First Patch 09 Rev Sep26 Master.wav", cut + np.arange(int((seconds - cut - 0.4) * rate)) / rate, seed)
bar = bar_seconds(seed)
truth["First Patch 09 Rev Sep26 Master.wav"] = {
    "First Patch 09 Rev Sep26 Premaster.wav": head9 + cut, "First Patch 08 Rev Sep12 Premaster.wav": head8 + cut,
    "changedIn08": [12 * bar, 16 * bar], **chain}

# Second Light: revision 05; the folder only has revision 04's pre-master.
seed, seconds = 22, 55.0
head4, cut = 2.1, 0.15
premaster("Second Light 04 Rev Sep20 Premaster.wav", seconds, head4, 0.7, seed=seed, bass_gain=1.8, changed_bars=(8, 12))
chain = master("Second Light 05 Rev Oct02 Master.wav", cut + np.arange(int((seconds - cut - 0.3) * rate)) / rate, seed)
bar = bar_seconds(seed)
truth["Second Light 05 Rev Oct02 Master.wav"] = {"Second Light 04 Rev Sep20 Premaster.wav": head4 + cut,
                                                 "changedIn04": [8 * bar, 12 * bar], **chain}

# Long Way Home: the master is a short edit without bars 16 to 24; the pre-master is the long version.
seed, seconds = 23, 70.0
head, cut = 0.6, 0.2
bar = bar_seconds(seed)
a, b = 16 * bar, 24 * bar
premaster("Long Way Home 03 Rev Oct10 Premaster.wav", seconds, head, 1.2, seed=seed)
t = cut + np.arange(int((seconds - (b - a) - cut - 0.5) * rate)) / rate
song = np.where(t < a, t, t + (b - a))
chain = master("Long Way Home 03 Rev Oct10 Master.wav", song, seed)
truth["Long Way Home 03 Rev Oct10 Master.wav"] = {
    "Long Way Home 03 Rev Oct10 Premaster.wav": head + cut, "afterTheEdit": head + cut + (b - a),
    "editAtMasterSeconds": a - cut, "removedSeconds": b - a, **chain}

with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
for k, v in truth.items():
    print(k, json.dumps({x: (round(y, 4) if isinstance(y, float) else y) for x, y in v.items() if x != "kind"}))
