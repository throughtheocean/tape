"""Shared pieces of the pre-master test media: the music, the WAV writer and the mastering chains."""
import wave

import numpy as np

CEILING = 10 ** (-1 / 20)


def music(t, seed, hats_gain=1.0, bass_gain=1.0, changed_bars=None):
    """Stereo music at times t (seconds): kick, hats, bass and a chord, a 4/4 groove at 96 to 134 BPM drawn from `seed`,
    with a verse/chorus level change every 8 bars so the loudness has a shape a compressor can flatten.
    A revision: `hats_gain`, `bass_gain` scale one element; in `changed_bars` (first, end) the bass and chord differ."""
    rng = np.random.default_rng(seed)
    bpm = rng.uniform(96, 134)
    beat = 60 / bpm
    out = np.zeros((2, len(t)))
    tau = np.mod(t, beat)
    kick = np.sin(2 * np.pi * (45 * tau + 75 / 30 * (1 - np.exp(-30 * tau)))) * np.exp(-tau * 9)
    out += 0.55 * kick
    eighth = beat / 2
    th = np.mod(t, eighth)
    noise = np.sin(t * 91234.567 + np.sin(t * 7345.1) * 50) * np.sin(t * 13771.3)
    hats = noise * np.exp(-th * 70) * hats_gain
    out[0] += 0.18 * hats
    out[1] += 0.10 * hats
    bar = 4 * beat
    roots = 55 * 2 ** (rng.integers(0, 7, size=64) / 12)
    chords = 220 * 2 ** (rng.integers(0, 12, size=32) / 12)
    bar_index = np.floor(t / bar).astype(int)
    idx = bar_index % 64
    ci = np.floor(t / (2 * bar)).astype(int) % 32
    root = roots[idx]
    chord = chords[ci]
    if changed_bars:
        other = np.random.default_rng(seed + 1000)
        roots2 = 55 * 2 ** (other.integers(0, 7, size=64) / 12)
        chords2 = 220 * 2 ** (other.integers(0, 12, size=32) / 12)
        inside = (bar_index >= changed_bars[0]) & (bar_index < changed_bars[1])
        root = np.where(inside, roots2[idx], root)
        chord = np.where(inside, chords2[ci], chord)
    tb = np.mod(t, beat)
    out += 0.25 * bass_gain * np.sin(2 * np.pi * root * t) * (0.6 + 0.4 * np.exp(-tb * 4))
    pad = sum(np.sin(2 * np.pi * chord * k * t) for k in (1, 1.25, 1.5)) / 3
    out[0] += 0.08 * pad
    out[1] += 0.14 * pad
    sections = 0.55 + 0.45 * (np.floor(t / (8 * bar)).astype(int) % 2)
    return out * sections


def bar_seconds(seed):
    """The length of one bar of `music(..., seed)`."""
    return 4 * 60 / np.random.default_rng(seed).uniform(96, 134)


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


def tilt(x, rate, db, f0):
    """First-order tilt: -db/2 below f0, +db/2 above, as the analog shelf's response (minimum phase) on the FFT grid.
    One second of zeros on the end keeps the tail from wrapping round."""
    pad = rate
    n = x.shape[1] + pad
    f = np.fft.rfftfreq(n, 1 / rate)
    k = 10 ** (db / 40)
    s = 1j * f / f0
    h = k * (s + 1 / k) / (s + k)
    y = np.fft.irfft(np.fft.rfft(x, n=n, axis=1) * h, n=n, axis=1)
    return y[:, :x.shape[1]]


def compress(x, rate, threshold_db, ratio, attack=0.03, release=0.4, block=0.005):
    """A slow feed-forward compressor on the stereo RMS in 5 ms blocks; gain interpolated between block centres."""
    b = int(rate * block)
    nb = x.shape[1] // b + 1
    padded = np.zeros((2, nb * b))
    padded[:, :x.shape[1]] = x
    rms = np.sqrt(np.mean(padded.reshape(2, nb, b) ** 2, axis=(0, 2)) + 1e-12)
    level = 20 * np.log10(rms)
    want = np.minimum(0, (threshold_db - level) * (1 - 1 / ratio))
    ga, gr = np.exp(-block / attack), np.exp(-block / release)
    g = np.zeros(nb)
    cur = 0.0
    for i in range(nb):
        coef = ga if want[i] < cur else gr
        cur = coef * cur + (1 - coef) * want[i]
        g[i] = cur
    centres = (np.arange(nb) + 0.5) * b
    gain = 10 ** (np.interp(np.arange(x.shape[1]), centres, g) / 20)
    return x * gain


def soft_clip(x, drive):
    return np.tanh(drive * x) / drive


def easy_chain(x):
    """3 dB of gain into the hard ceiling."""
    return np.clip(x * 10 ** (3 / 20), -CEILING, CEILING), {"kind": "easy", "gainDB": 3}


def hard_chain(x, rate, rng):
    """Tilt EQ, slow compressor, soft clipping, then 4 dB into the hard ceiling; the settings drawn from `rng`."""
    db = float(rng.choice([-1, 1]) * rng.uniform(2, 4) * 2)
    f0 = float(rng.uniform(600, 2000))
    thr = float(rng.uniform(-22, -16))
    ratio = float(rng.uniform(3, 5))
    drive = float(rng.uniform(2, 4))
    x = tilt(x, rate, db, f0)
    x = compress(x, rate, thr, ratio)
    x = x / np.max(np.abs(x)) * 0.9
    x = soft_clip(x, drive)
    x = x / np.max(np.abs(x)) * 10 ** (4 / 20)
    chain = {"kind": "hard", "tiltDB": round(db, 2), "tiltHz": round(f0), "compThresholdDB": round(thr, 1),
             "compRatio": round(ratio, 2), "softClipDrive": round(drive, 2), "intoCeilingDB": 4}
    return np.clip(x, -CEILING, CEILING), chain
