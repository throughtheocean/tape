#!/usr/bin/env python3
"""Test media for master and pre-master per track: six pairs in /tmp/tape-pre/.

Each pair is one piece of music (kick, hats, bass and a chord, different per track), written twice:
  pre-master  tape-pre-NN-premaster.wav: 0 to 3 s of silence, the music at half level, 0 to 3 s of silence.
  master      tape-pre-NN-master.wav:    the same music 3 dB louder into a hard ceiling at -1 dBFS, cut tighter:
              it starts `cut` seconds into the music and ends `cut_end` seconds before its end.
So the master's first sample lies at head + cut seconds in the pre-master: that is the true offset, written to
/tmp/tape-pre/truth.json by master file name. Track 03's pre-master is 96 kHz, track 05's is 44.1 kHz; all
others are 48 kHz 24-bit stereo. The music is built from time, not from samples, so it is the same at every rate.
Usage: python3 scripts/selftest/make-premaster-media.py [folder]
"""
import json
import os
import sys
import wave

import numpy as np

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/tape-pre"
os.makedirs(folder, exist_ok=True)


def music(t, seed):
    """Stereo music at times t (seconds): a 4/4 groove at 100 to 130 BPM, the pattern drawn from `seed`."""
    rng = np.random.default_rng(seed)
    bpm = rng.uniform(100, 130)
    beat = 60 / bpm
    out = np.zeros((2, len(t)))
    # Kick on every beat, a pitch drop from 120 to 45 Hz.
    tau = np.mod(t, beat)
    kick = np.sin(2 * np.pi * (45 * tau + 75 / 30 * (1 - np.exp(-30 * tau)))) * np.exp(-tau * 9)
    out += 0.55 * kick
    # Hats on eighths, from a fixed hash of time (the same at any rate), panned left.
    eighth = beat / 2
    th = np.mod(t, eighth)
    noise = np.sin(t * 91234.567 + np.sin(t * 7345.1) * 50) * np.sin(t * 13771.3)
    hats = noise * np.exp(-th * 70)
    out[0] += 0.18 * hats
    out[1] += 0.10 * hats
    # Bass: one root per bar from the seed.
    bar = 4 * beat
    roots = 55 * 2 ** (rng.integers(0, 7, size=64) / 12)
    idx = np.floor(t / bar).astype(int) % 64
    tb = np.mod(t, beat)
    out += 0.25 * np.sin(2 * np.pi * roots[idx] * t) * (0.6 + 0.4 * np.exp(-tb * 4))
    # A chord that changes every two bars, panned right.
    chords = 220 * 2 ** (rng.integers(0, 12, size=32) / 12)
    ci = np.floor(t / (2 * bar)).astype(int) % 32
    pad = sum(np.sin(2 * np.pi * chords[ci] * k * t) for k in (1, 1.25, 1.5)) / 3
    out[0] += 0.08 * pad
    out[1] += 0.14 * pad
    return out


def write(path, x, rate):
    full = (1 << 23) - 1
    v = np.clip(np.round(x * full), -full - 1, full).astype("<i4")
    inter = np.stack([v[0], v[1]], axis=1).reshape(-1)
    raw = inter.view(np.uint8).reshape(-1, 4)[:, :3].tobytes()
    with wave.open(path, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(3)
        w.setframerate(rate)
        w.writeframes(raw)


rng = np.random.default_rng(7)
truth = {}
for n in range(1, 7):
    seconds = 12 + 2 * n  # 14 to 24 s of music
    pre_rate = {3: 96000, 5: 44100}.get(n, 48000)
    master_rate = 48000
    head = round(rng.uniform(0, 3) * pre_rate) / pre_rate
    tail = round(rng.uniform(0, 3) * pre_rate) / pre_rate
    cut = round(rng.uniform(0.05, 0.6) * master_rate) / master_rate
    cut_end = round(rng.uniform(0.1, 0.8) * master_rate) / master_rate
    # Pre-master: silence, music at half level, silence.
    total = head + seconds + tail
    tp = np.arange(int(round(total * pre_rate))) / pre_rate
    body = (tp >= head) & (tp < head + seconds)
    pre = np.zeros((2, len(tp)))
    pre[:, body] = 0.5 * music(tp[body] - head, n)
    # Master: from `cut` to `seconds - cut_end` of the music, 3 dB louder into a ceiling at -1 dBFS.
    tm = cut + np.arange(int(round((seconds - cut - cut_end) * master_rate))) / master_rate
    ceiling = 10 ** (-1 / 20)
    master = np.clip(0.5 * 1.4125 * music(tm, n), -ceiling, ceiling)
    pre_path = f"{folder}/tape-pre-{n:02d}-premaster.wav"
    master_path = f"{folder}/tape-pre-{n:02d}-master.wav"
    write(pre_path, pre, pre_rate)
    write(master_path, master, master_rate)
    offset = head + cut
    truth[os.path.basename(master_path)] = {"offset": offset, "head": head, "tail": tail, "cut": cut, "cutEnd": cut_end,
                                            "premaster": os.path.basename(pre_path), "premasterRate": pre_rate}
    print(f"{n:02d}: music {seconds} s, pre-master {total:.3f} s at {pre_rate} Hz (head {head:.3f} s, tail {tail:.3f} s), "
          f"master {len(tm) / master_rate:.3f} s (cut {cut:.3f} s, end cut {cut_end:.3f} s), offset {offset:+.5f} s")

# Pair 07 for the coverage warning: the pre-master holds less than the master, from 0.20 s in to 0.45 s before
# its end, so its offset is negative (-0.20 s).
seconds, rate = 12, 48000
tm = np.arange(seconds * rate) / rate
write(f"{folder}/tape-pre-07-master.wav", np.clip(0.7 * music(tm, 7), -0.89, 0.89), rate)
tp = 0.2 + np.arange(int((seconds - 0.2 - 0.45) * rate)) / rate
write(f"{folder}/tape-pre-07-premaster.wav", 0.5 * music(tp, 7), rate)
truth["tape-pre-07-master.wav"] = {"offset": -0.2, "premaster": "tape-pre-07-premaster.wav", "premasterRate": rate}
print(f"07: coverage pair, pre-master from 0.20 s to {seconds - 0.45:.2f} s of the master, offset -0.20000 s")
# Something else entirely, for a pre-master that does not match: the same instruments, another pattern and tempo.
tu = np.arange(16 * rate) / rate
write(f"{folder}/tape-pre-unrelated.wav", 0.5 * music(tu, 99), rate)
print(f"{folder}/tape-pre-unrelated.wav: unrelated music")

with open(f"{folder}/truth.json", "w") as f:
    json.dump(truth, f, indent=1)
print(f"{folder}/truth.json")
