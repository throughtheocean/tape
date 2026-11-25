#!/usr/bin/env python3
"""Test media for Add Pre-masters: an album of twelve masters and their pre-masters in /tmp/tape-album/.

  masters/      twelve masters, named the way masters get named ("01 Night Drive - Master.wav", "03 Paper Moon_MST.wav").
  premasters/   their pre-masters, named another way ("01 Night Drive premaster.wav", "02_Halo_pre-master_24b.wav"),
                except track 08's, which is called "Bounce final v7.wav"; and one unrelated file, "Demo idea 3.wav".

Each pre-master is one piece of music with 0 to 3 s of silence around it. Its master is cut tighter and processed:
  easy (01 to 04):  3 dB of gain into a hard ceiling at -1 dBFS.
  hard (05 to 12):  a tilt EQ (+-2 to 4 dB around 600 Hz to 2 kHz, first-order shelves, minimum phase), a slow
                    compressor (3:1 to 5:1, 30 ms attack, 400 ms release, on 5 ms RMS blocks), soft clipping (tanh,
                    drive 2 to 4), then gain into the ceiling at -1 dBFS.
Track 09 is "Mastermind", to check that a title holding "master" is not cut. Track 03's pre-master is 96 kHz, track 06's
44.1 kHz, track 10's 96 kHz; everything else is 48 kHz 24-bit stereo. The true offsets (head + cut) go to
/tmp/tape-album/truth.json by master file name, with each master's chain.
Usage: python3 scripts/selftest/make-premaster-album.py [folder]
"""
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import easy_chain, hard_chain, music, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-album"


rng = np.random.default_rng(2026)
titles = ["Night Drive", "Halo", "Paper Moon", "Saltwater", "Glass House", "Undertow", "Fever Dream", "Lantern",
          "Mastermind", "Low Tide", "Northern Line", "Goodnight"]
master_names = ["{n} {t} - Master", "{n} {t} master v3", "{n} {t}_MST", "{n} {t} - Master 2025-11-02", "{n} {t} (Master)",
                "{n} {t} - Master", "{n} {t} master", "{n} {t} - Master", "{n} {t} - Master", "{n} {t}_master_final",
                "{n} {t} - Master", "{n} {t} - MASTER"]
pre_names = ["{n} {t} premaster", "{n}_{u}_pre-master_24b", "{n} {t}_pre_master", "{n} {t} Pre Master", "{n} {t} (Premaster)",
             "{n} {t} premaster 44k", "{n} {t} - Pre-master", "Bounce final v7", "{n} {t} premaster", "{n}_{u}_PREMASTER",
             "{n} {t} premaster", "{n} {t} - Premaster mix 4"]
pre_rates = {3: 96000, 6: 44100, 10: 96000}
os.makedirs(f"{folder}/masters", exist_ok=True)
os.makedirs(f"{folder}/premasters", exist_ok=True)
for d in ("masters", "premasters"):
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")
truth = {}
for n in range(1, 13):
    t = titles[n - 1]
    nn = f"{n:02d}"
    fields = {"n": nn, "t": t, "u": t.replace(" ", "_")}
    seconds = float(rng.uniform(40, 70))
    pre_rate = pre_rates.get(n, 48000)
    master_rate = 48000
    head = round(rng.uniform(0, 3) * pre_rate) / pre_rate
    tail = round(rng.uniform(0, 3) * pre_rate) / pre_rate
    cut = round(rng.uniform(0.05, 0.6) * master_rate) / master_rate
    cut_end = round(rng.uniform(0.1, 0.8) * master_rate) / master_rate
    total = head + seconds + tail
    tp = np.arange(int(round(total * pre_rate))) / pre_rate
    body = (tp >= head) & (tp < head + seconds)
    pre = np.zeros((2, len(tp)))
    pre[:, body] = 0.5 * music(tp[body] - head, n)
    tm = cut + np.arange(int(round((seconds - cut - cut_end) * master_rate))) / master_rate
    x = 0.5 * music(tm, n)
    x, chain = easy_chain(x) if n <= 4 else hard_chain(x, master_rate, rng)
    master_name = master_names[n - 1].format(**fields) + ".wav"
    pre_name = pre_names[n - 1].format(**fields) + ".wav"
    write(f"{folder}/masters/{master_name}", x, master_rate)
    write(f"{folder}/premasters/{pre_name}", pre, pre_rate)
    offset = head + cut
    truth[master_name] = {"offset": offset, "premaster": pre_name, "premasterRate": pre_rate, "head": head, "cut": cut, **chain}
    print(f"{nn} {master_name:38s} <- {pre_name:38s} {chain['kind']:4s} {seconds:5.1f} s, pre {pre_rate} Hz, offset {offset:+.5f} s")

tu = np.arange(50 * 48000) / 48000
write(f"{folder}/premasters/Demo idea 3.wav", 0.5 * music(tu, 99), 48000)
print("unrelated: premasters/Demo idea 3.wav")
with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
print(f"{folder}/truth.json")
