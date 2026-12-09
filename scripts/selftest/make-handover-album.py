#!/usr/bin/env python3
"""Test media for the clean version (handover step 1): twelve masters, and one folder with their twelve pre-masters and
eight clean versions, in /tmp/tape-handover/.

  masters/   "01 Night Drive - Master.wav" … ; track 04 is revision 09 ("04 Saltwater Rev 09 Master.wav").
  versions/  the pre-masters ("01 Night Drive premaster.wav", "02_Halo_PREMASTER_24b.wav", …) and the cleans of 01 to 05,
             07, 09 and 11 ("01 Night Drive clean.wav", "03 Paper Moon - Clean premaster.wav", "05_Glass_House_CLEAN.wav",
             …), plus "04 Saltwater Rev 08 Clean.wav", another revision's clean, which must not be chosen.

The chain: the clean is the music; the pre-master is the clean through a tilt EQ and a slow compressor; the master is
the pre-master through soft clipping and a hard ceiling at -1 dBFS, cut tighter. Clean and pre-master each get their
own 0.2 to 3 s of silence before and after. Track 06's pre-master is 44.1 kHz and track 09's clean 96 kHz; everything
else is 48 kHz 24-bit stereo. The true offsets (head + cut) of pre-master and clean go to /tmp/tape-handover/truth.json
by master file name, as {"offset": pre-master, "clean": clean}.
Usage: python3 scripts/selftest/make-handover-album.py [folder]
"""
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from premaster_media import CEILING, compress, music, soft_clip, tilt, write  # noqa: E402

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-handover"

rng = np.random.default_rng(1208)
titles = ["Night Drive", "Halo", "Paper Moon", "Saltwater", "Glass House", "Undertow", "Fever Dream", "Lantern",
          "Mastermind", "Low Tide", "Northern Line", "Goodnight"]
master_names = ["{n} {t} - Master", "{n} {t} master v3", "{n} {t}_MST", "{n} {t} Rev 09 Master", "{n} {t} (Master)",
                "{n} {t} - Master", "{n} {t} master", "{n} {t} - Master", "{n} {t} - Master", "{n} {t}_master_final",
                "{n} {t} - Master", "{n} {t} - MASTER"]
pre_names = ["{n} {t} premaster", "{n}_{u}_PREMASTER_24b", "{n} {t}_pre_master", "{n} {t} Rev 09 Premaster",
             "{n} {t} (Premaster)", "{n} {t} premaster 44k", "{n} {t} - Pre-master", "{n} {t} premaster",
             "{n} {t} premaster", "{n}_{u}_premaster", "{n} {t} premaster", "{n} {t} - Premaster mix 4"]
clean_names = {1: "{n} {t} clean", 2: "{n}_{u}_clean_24b", 3: "{n} {t} - Clean premaster", 4: "{n} {t} Rev 09 Clean",
               5: "{n}_{u}_CLEAN", 7: "{n} {t} (Clean)", 9: "{n} {t} clean 96k", 11: "{n} {t} - clean"}
pre_rates = {6: 44100}
clean_rates = {9: 96000}
master_rate = 48000
for d in ("masters", "versions"):
    os.makedirs(f"{folder}/{d}", exist_ok=True)
    for name in os.listdir(f"{folder}/{d}"):
        os.remove(f"{folder}/{d}/{name}")


def padded(body_fn, seconds, rate, head, tail):
    """`body_fn(t)` for t in [0, seconds) with `head` and `tail` seconds of silence around it."""
    total = head + seconds + tail
    t = np.arange(int(round(total * rate))) / rate
    inside = (t >= head) & (t < head + seconds)
    out = np.zeros((2, len(t)))
    out[:, inside] = body_fn(t[inside] - head)
    return out


truth = {}
for n in range(1, 13):
    t = titles[n - 1]
    nn = f"{n:02d}"
    fields = {"n": nn, "t": t, "u": t.replace(" ", "_")}
    seconds = float(rng.uniform(35, 55))
    db = float(rng.choice([-1, 1]) * rng.uniform(2, 4) * 2)
    f0 = float(rng.uniform(600, 2000))
    thr = float(rng.uniform(-22, -16))
    ratio = float(rng.uniform(3, 5))
    drive = float(rng.uniform(2, 4))
    pre_rate = pre_rates.get(n, 48000)
    clean_rate = clean_rates.get(n, 48000)
    head_p = round(rng.uniform(0.2, 3) * pre_rate) / pre_rate
    tail_p = round(rng.uniform(0.2, 3) * pre_rate) / pre_rate
    head_c = round(rng.uniform(0.2, 3) * clean_rate) / clean_rate
    tail_c = round(rng.uniform(0.2, 3) * clean_rate) / clean_rate
    cut = round(rng.uniform(0.05, 0.6) * master_rate) / master_rate
    cut_end = round(rng.uniform(0.1, 0.8) * master_rate) / master_rate

    def clean_music(tt, n=n):
        return 0.5 * music(tt, n)

    def premaster_music(tt, rate):
        x = tilt(clean_music(tt), rate, db, f0)
        return compress(x, rate, thr, ratio)

    # The pre-master's processing runs on the music alone, so the same chain at the master's rate gives the master's body.
    pre_body = premaster_music(np.arange(int(round(seconds * pre_rate))) / pre_rate, pre_rate)
    pre = np.zeros((2, int(round((head_p + seconds + tail_p) * pre_rate))))
    start = int(round(head_p * pre_rate))
    pre[:, start:start + pre_body.shape[1]] = pre_body
    peak = np.max(np.abs(pre))
    pre = pre / peak * 0.9

    m_body = premaster_music(np.arange(int(round(seconds * master_rate))) / master_rate, master_rate) / peak * 0.9
    m = m_body[:, int(round(cut * master_rate)):int(round((seconds - cut_end) * master_rate))]
    m = soft_clip(m, drive)
    m = np.clip(m / np.max(np.abs(m)) * 10 ** (4 / 20), -CEILING, CEILING)

    master_name = master_names[n - 1].format(**fields) + ".wav"
    pre_name = pre_names[n - 1].format(**fields) + ".wav"
    write(f"{folder}/masters/{master_name}", m, master_rate)
    write(f"{folder}/versions/{pre_name}", pre, pre_rate)
    entry = {"offset": head_p + cut, "premaster": pre_name, "premasterRate": pre_rate, "headPremaster": head_p, "cut": cut,
             "tiltDB": round(db, 2), "tiltHz": round(f0), "compThresholdDB": round(thr, 1), "compRatio": round(ratio, 2),
             "softClipDrive": round(drive, 2)}
    line = f"{nn} {master_name:34s} <- {pre_name:34s} pre {head_p + cut:+.5f} s"
    if n in clean_names:
        clean_name = clean_names[n].format(**fields) + ".wav"
        write(f"{folder}/versions/{clean_name}", padded(clean_music, seconds, clean_rate, head_c, tail_c), clean_rate)
        entry.update({"clean": head_c + cut, "cleanFile": clean_name, "cleanRate": clean_rate, "headClean": head_c})
        line += f", {clean_name:30s} clean {head_c + cut:+.5f} s"
    truth[master_name] = entry
    print(line)

# Another revision's clean of track 04: other bars in the middle, named with Rev 08.
fields = {"n": "04", "t": "Saltwater"}
decoy_seconds = 40.0
decoy = padded(lambda tt: 0.5 * music(tt, 4, changed_bars=(4, 8)), decoy_seconds, 48000, 1.0, 1.0)
write(f"{folder}/versions/04 Saltwater Rev 08 Clean.wav", decoy, 48000)
print("decoy: versions/04 Saltwater Rev 08 Clean.wav")
with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
print(f"{folder}/truth.json")
