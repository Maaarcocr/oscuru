"""The film's sound: effects on the picture's cues and a temp score, synthesised (nothing sampled),
48 kHz stereo. Written as stems (music, effects) and their mix; tools/master.sh brings the mix to
-24 LKFS integrated, -2 dBTP (ATSC A/85) as it encodes.

    python3 tools/sound.py         # build/audio/{music,effects,mix}.wav

The score is a placeholder for a composer's: its cues and tempo are in the README's cue sheet.
"""
import math
import os
import sys
import wave

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import timeline as T  # noqa: E402

SR = 48000
N = int(round(T.FRAMES / T.FPS * SR))
OUT = os.path.join(T.BUILD, 'audio')
rng = np.random.default_rng(20261205)


def at(frame):
    """A frame's time, in samples."""
    return int(round(frame / T.FPS * SR))


def secs(n):
    return np.arange(int(n)) / SR


# --- Signal tools -----------------------------------------------------------------------------------

def place(bus, sound, frame=None, sample=None, gain=1.0, pan=0.0):
    """Adds a mono or stereo sound to a stereo bus, at a frame (or sample), panned (-1..1, equal power)."""
    start = at(frame) if sample is None else sample
    if sound.ndim == 1:
        l, r = math.cos((pan + 1) * math.pi / 4), math.sin((pan + 1) * math.pi / 4)
        sound = np.stack([sound * l * math.sqrt(2), sound * r * math.sqrt(2)], 1)
    end = min(len(bus), start + len(sound))
    if end > max(start, 0):
        s0 = max(0, -start)
        bus[max(start, 0):end] += gain * sound[s0:end - start]


def fft_filter(x, gain_of_freq):
    """A fixed filter, as a gain per frequency (zero-phase)."""
    n = len(x)
    size = 1 << (n - 1).bit_length()
    spec = np.fft.rfft(x, size, axis=0)
    f = np.fft.rfftfreq(size, 1 / SR)
    g = gain_of_freq(f)
    if spec.ndim == 2:
        g = g[:, None]
    return np.fft.irfft(spec * g, size, axis=0)[:n]


def lowpass(x, fc, order=2):
    return fft_filter(x, lambda f: 1 / np.sqrt(1 + (f / fc) ** (2 * order)))


def highpass(x, fc, order=2):
    return fft_filter(x, lambda f: 1 / np.sqrt(1 + (fc / np.maximum(f, 1e-3)) ** (2 * order)))


def bandpass(x, fc, q=1.0):
    return fft_filter(x, lambda f: 1 / np.sqrt(1 + (q * (f / fc - fc / np.maximum(f, 1e-3))) ** 2))


def stft_filter(x, gain, hop=512, size=2048):
    """A filter that changes over time: gain(t seconds, freqs) -> gains, applied frame by frame."""
    win = np.hanning(size)
    pad = np.concatenate([np.zeros(size), x, np.zeros(size)])
    out = np.zeros_like(pad)
    norm = np.zeros_like(pad)
    freqs = np.fft.rfftfreq(size, 1 / SR)
    for i in range(0, len(pad) - size, hop):
        seg = pad[i:i + size] * win
        t = (i - size + size / 2) / SR
        spec = np.fft.rfft(seg) * gain(t, freqs)
        out[i:i + size] += np.fft.irfft(spec, size) * win
        norm[i:i + size] += win ** 2
    out /= np.maximum(norm, 1e-6)
    return out[size:size + len(x)]


def env(n, attack, release, curve=4.0):
    """Attack then an exponential-ish release, in seconds, over n samples."""
    t = secs(n)
    a = np.clip(t / max(attack, 1e-4), 0, 1)
    r = np.exp(-curve * np.clip(t - attack, 0, None) / max(release, 1e-4))
    return a * r


def adsr(n, a, d, s, r):
    t = secs(n)
    dur = n / SR
    e = np.where(t < a, t / max(a, 1e-4), np.where(t < a + d, 1 - (1 - s) * (t - a) / max(d, 1e-4), s))
    rel = np.clip((dur - t) / max(r, 1e-4), 0, 1)
    return e * rel


def note(name):
    names = {'C': 0, 'C#': 1, 'D': 2, 'D#': 3, 'E': 4, 'F': 5, 'F#': 6, 'G': 7, 'G#': 8, 'A': 9, 'A#': 10, 'B': 11}
    pitch, octave = name[:-1], int(name[-1])
    return 440 * 2 ** ((names[pitch] + 12 * (octave + 1) - 69) / 12)


def stereo_noise(n):
    return rng.standard_normal((n, 2))


# --- Instruments ------------------------------------------------------------------------------------

def pluck(freq, dur, bright=0.5, decay=0.996):
    """Karplus-Strong: a plucked string (the lemon's mandolin)."""
    n = int(dur * SR)
    period = max(2, int(round(SR / freq)))
    buf = rng.uniform(-1, 1, period)
    buf = lowpass(buf, 2000 + 9000 * bright)
    out = np.zeros(n)
    # Vectorised by periods: each period is the last, averaged with itself shifted (the loop's lowpass).
    cur = buf.copy()
    for i in range(0, n, period):
        m = min(period, n - i)
        out[i:i + m] = cur[:m]
        cur = decay * 0.5 * (cur + np.roll(cur, -1))
    out *= env(n, 0.001, dur, 2.5)
    return out


def saw(freq, n, detune=0.0):
    t = secs(n)
    ph = (freq * (1 + detune) * t) % 1.0
    return 2 * ph - 1


def pad(freqs, dur, cutoff=1800, detunes=(-0.006, 0.0, 0.0055), attack=1.2, release=1.6):
    n = int(dur * SR)
    out = np.zeros((n, 2))
    for i, f in enumerate(freqs):
        for j, d in enumerate(detunes):
            s = saw(f, n, d) * (0.6 if j == 1 else 0.45)
            side = (j - 1) * 0.5
            out[:, 0] += s * (1 - side) / 2
            out[:, 1] += s * (1 + side) / 2
    out = lowpass(out, cutoff, 2)
    out *= adsr(n, attack, 0.5, 0.85, release)[:, None]
    return out / (len(freqs) * len(detunes))


def kick(level=1.0):
    n = int(0.45 * SR)
    t = secs(n)
    f = 46 + 90 * np.exp(-t * 28)
    ph = 2 * np.pi * np.cumsum(f) / SR
    body = np.sin(ph) * np.exp(-t * 7.5)
    click = highpass(rng.standard_normal(n), 2500) * np.exp(-t * 400) * 0.25
    return (body + click) * level


def sub_drop(dur=2.4, f0=62, f1=28):
    n = int(dur * SR)
    t = secs(n)
    f = f1 + (f0 - f1) * np.exp(-t * 2.2)
    ph = 2 * np.pi * np.cumsum(f) / SR
    return np.sin(ph) * env(n, 0.004, dur, 3.0)


def click(bright=1.0, body=1.0):
    """A detent: a tick of metal, its ring, and the thump of the barrel."""
    n = int(0.25 * SR)
    t = secs(n)
    tick = highpass(rng.standard_normal(n), 3000) * np.exp(-t * 900)
    ring = sum(a * np.sin(2 * np.pi * f * t) * np.exp(-t * d) for f, a, d in
               ((3120, 0.35, 60), (5710, 0.25, 85), (8230, 0.18, 120), (1880, 0.2, 45)))
    thump = np.sin(2 * np.pi * 70 * t) * np.exp(-t * 35)
    return tick * 0.9 * bright + ring * 0.5 * bright + thump * 0.6 * body


def shutter():
    """A mechanical shutter: the curtain's two clicks and the whirr between them."""
    n = int(0.3 * SR)
    t = secs(n)
    out = np.zeros(n)
    for start, level in ((0, 1.0), (int(0.042 * SR), 0.75)):
        m = n - start
        tt = secs(m)
        burst = highpass(rng.standard_normal(m), 1800) * np.exp(-tt * 260)
        res = sum(a * np.sin(2 * np.pi * f * tt) * np.exp(-tt * d) for f, a, d in ((2350, 0.4, 70), (4400, 0.3, 90), (920, 0.3, 50)))
        out[start:] += level * (burst + 0.6 * res)
    whirr = bandpass(rng.standard_normal(n), 3200, 2.0) * np.clip(1 - np.abs(t - 0.021) / 0.022, 0, 1) * 0.35
    thump = np.sin(2 * np.pi * 85 * t) * np.exp(-t * 40) * 0.8
    return out + whirr + thump


def key_tap(i):
    n = int(0.08 * SR)
    t = secs(n)
    tone = 2600 + 500 * math.sin(i * 1.7)
    s = bandpass(rng.standard_normal(n), tone, 1.5) * np.exp(-t * 180)
    s += np.sin(2 * np.pi * 180 * t) * np.exp(-t * 90) * 0.25
    return s


def chime(freq, dur=2.0, level=1.0):
    n = int(dur * SR)
    t = secs(n)
    partials = ((1.0, 1.0, 2.2), (2.0, 0.35, 3.5), (2.76, 0.28, 4.5), (5.4, 0.12, 7.0), (8.93, 0.05, 10.0))
    s = sum(a * np.sin(2 * np.pi * freq * r * t) * np.exp(-t * d) for r, a, d in partials)
    return s * env(n, 0.002, dur, 0.1) * level


def cymbal(dur, rising=False):
    """A cymbal: bright noise and its shimmer, struck and dying away, or swelling (reversed) up to its end."""
    n = int(dur * SR)
    t = secs(n)
    x = highpass(stereo_noise(n), 3500) + 0.6 * bandpass(stereo_noise(n), 6500, 2.5)
    e = (t / dur) ** 3 * np.clip((dur - t) / 0.01, 0, 1) if rising else np.exp(-t * 2.2) * np.clip(t / 0.002, 0, 1)
    return x * e[:, None]


def whoosh(dur, f0, f1, q=1.6, shape=None, stereo=True):
    """Noise through a band that sweeps from f0 to f1 (Hz), under an envelope."""
    n = int(dur * SR)
    x = stereo_noise(n) if stereo else rng.standard_normal(n)
    out = []
    chans = [x[:, 0], x[:, 1]] if stereo else [x]
    for ch in chans:
        def gain(tsec, f):
            p = np.clip(tsec / dur, 0, 1)
            fc = f0 * (f1 / f0) ** p
            return 1 / np.sqrt(1 + (q * (f / fc - fc / np.maximum(f, 1))) ** 2)
        out.append(stft_filter(ch, gain))
    y = np.stack(out, 1) if stereo else out[0]
    e = shape(secs(n) / dur) if shape else np.sin(np.pi * secs(n) / dur) ** 2
    return y * (e[:, None] if stereo else e)


def reverb(x, seconds=2.4, predelay=0.018, damp=4500, mix=0.3):
    """Convolution with a decaying, darkening noise: a hall."""
    n = int(seconds * SR)
    t = secs(n)
    ir = stereo_noise(n) * np.exp(-6.9 * t / seconds)[:, None]
    ir = np.stack([stft_filter(ir[:, c], lambda tt, f: 1 / np.sqrt(1 + (f / (damp * math.exp(-tt * 1.2) + 400)) ** 2)) for c in (0, 1)], 1)
    ir = np.concatenate([np.zeros((int(predelay * SR), 2)), ir])
    ir /= np.sqrt((ir ** 2).sum(0, keepdims=True))
    size = 1 << (len(x) + len(ir) - 1).bit_length()
    wet = np.fft.irfft(np.fft.rfft(x, size, axis=0) * np.fft.rfft(ir, size, axis=0), size, axis=0)[:len(x)]
    return x * (1 - mix) + wet * mix * 3.0


# --- The score ------------------------------------------------------------------------------------

BEAT = 12           # frames to a beat (119.88 beats a minute)
GRID = T.PULLBACK[0] - 1   # the first beat (175): the world arrives; the shutter falls on a beat (235)


def beat(n):
    return GRID + BEAT * n


def score():
    music = np.zeros((N, 2))
    drums = np.zeros((N, 2))
    kicks = []         # (frame, how hard): the score ducks under each kick
    # Before the world: a low drone, and a swell as the lens comes out of the dark and closes (D,
    # with an open fifth).
    drone = pad([note('D2'), note('A2')], T.seconds(GRID) + 1.5, cutoff=420, attack=2.5, release=1.2)
    place(music, drone, 0, gain=0.55)
    swell = pad([note('D4'), note('F#4'), note('A4'), note('E5')], T.seconds(T.IRIS[1] - T.LENS_IN[0]) + 1.5, cutoff=2400,
                attack=1.6, release=1.8)
    place(music, swell, T.LENS_IN[0], gain=0.32)
    # The lemon: its motif, plucked (the sonic logo: D5 A5 F#5, then D6 high and bright).
    for i, (nm, off) in enumerate((('D5', 0), ('A5', 3), ('F#5', 6), ('D6', 10))):
        place(music, pluck(note(nm), 2.2, bright=0.75), T.TING - 8 + off, gain=0.5 - 0.06 * i, pan=-0.3 + 0.2 * i)
    place(music, pad([note('D3'), note('A3'), note('D4'), note('F#4')], 2.4, cutoff=1500, attack=0.4), T.TING, gain=0.3)

    # From the world on: a pulse, bass, a bright arpeggio; a bar is four beats.
    chords = [('D', ['D2', 'A3', 'D4', 'F#4', 'A4']), ('B', ['B1', 'F#3', 'B3', 'D4', 'F#4']),
              ('G', ['G1', 'D3', 'G3', 'B3', 'D4']), ('A', ['A1', 'E3', 'A3', 'C#4', 'E4'])]
    inhale, land, again = beat(28), beat(30), beat(36)   # 511, 535, 607: into the photo, and as it is now, twice
    for b in range(7):
        name, notes = chords[b % 4]
        start = beat(4 * b)
        length = T.seconds(BEAT * 4)
        place(music, pad([note(n) for n in notes[1:]], length + 0.9, cutoff=1400 + 300 * min(b, 6), attack=0.08, release=0.9),
              start, gain=0.22 + 0.02 * min(b, 5))
        bass = pluck(note(notes[0]) * 2, length, bright=0.25, decay=0.999)
        place(music, lowpass(bass, 500), start, gain=0.55)
        # The pulse: half time under the camera, held back at the turn, driving while it works.
        if b != 2:
            hits = (0, 2) if b < 4 else (0, 1, 2, 3)
            for k in hits:
                place(drums, kick(0.7 if k % 2 == 0 else 0.4), beat(4 * b + k), gain=0.7)
                kicks.append((beat(4 * b + k), 0.7 if k % 2 == 0 else 0.4))
        if b >= 4:
            for k in range(4):
                hat = highpass(rng.standard_normal(int(0.06 * SR)), 7000) * np.exp(-secs(int(0.06 * SR)) * 70)
                place(music, hat, beat(4 * b + k) + BEAT / 2, gain=0.07, pan=0.35)
        # The arpeggio, in eighths, once the conversation starts.
        if b >= 3:
            arp = notes[2:] + [notes[3]]
            for e in range(8):
                nm = arp[e % len(arp)]
                f = note(nm[:-1] + str(int(nm[-1]) + 1))
                place(music, pluck(f, 0.6, bright=0.6), start + e * BEAT / 2, gain=0.16 + 0.015 * (b - 3), pan=-0.4 + 0.8 * (e % 2))
    # The reveal. As we push into the photo the drums drop out and the score breathes in on A, under
    # a rising cymbal, and lands on D as the photo fills the frame.
    rise = T.seconds(land - inhale)
    place(music, pad([note(n) for n in ('E3', 'A3', 'C#4', 'E4', 'A4')], rise + 0.3, cutoff=2400, attack=rise * 0.85, release=0.25),
          inhale, gain=2.0)
    place(music, cymbal(rise + 0.4, rising=True), land - (rise + 0.4) * T.FPS, gain=0.16)
    d_add9 = [note(n) for n in ('D3', 'A3', 'D4', 'F#4', 'A4', 'E5')]
    place(music, pad(d_add9, T.seconds(T.TO_BEFORE[0] + 4 - land), cutoff=3200, attack=0.03, release=0.5), land, gain=2.4)
    place(drums, kick(0.8), land, gain=0.7)
    kicks.append((land, 0.8))
    # As it was: the line takes the colour away and the score with it, to a dull, muffled B minor.
    was = T.seconds(T.TO_AFTER[0] + 6 - T.TO_BEFORE[0])
    place(music, lowpass(pad([note(n) for n in ('B2', 'F#3', 'B3', 'D4')], was, cutoff=900, attack=0.15, release=0.35), 700),
          T.TO_BEFORE[0], gain=2.2)
    place(music, lowpass(pluck(note('B1') * 2, was, bright=0.2, decay=0.9995), 300), T.TO_BEFORE[0] + 2, gain=0.5)
    # As it is now, slowly: A rises under the line with a cymbal and a pulse coming back, and the
    # whole score lands on D with it.
    rise = T.seconds(again - T.TO_AFTER[0])
    place(music, pad([note(n) for n in ('E3', 'A3', 'C#4', 'E4', 'A4')], rise + 0.3, cutoff=2600, attack=rise * 0.8, release=0.2),
          T.TO_AFTER[0], gain=2.2)
    place(music, cymbal(rise + 0.3, rising=True), again - (rise + 0.3) * T.FPS, gain=0.2)
    for k in range(3):
        place(drums, kick(0.35 + 0.15 * k), beat(33 + k), gain=0.6)
        kicks.append((beat(33 + k), 0.35 + 0.15 * k))
    place(music, pad(d_add9, T.seconds(T.CLOSE[0] - again) + 1.0, cutoff=3400, attack=0.02, release=1.0), again, gain=3.0)
    place(music, lowpass(pluck(note('D2'), 3.0, bright=0.3, decay=0.9995), 500), again, gain=0.75)
    place(drums, kick(1.0), again, gain=0.85)
    kicks.append((again, 1.0))
    place(music, cymbal(2.6), again, gain=0.16)
    place(music, sub_drop(1.8, 62, 32), again, gain=0.6)
    # The arpeggio, back with the colour, falling away as the lemon closes.
    eighths = int((T.CLOSE[0] + BEAT - again) / (BEAT / 2))
    for e in range(eighths):
        nm = ('D5', 'F#5', 'A5', 'F#5')[e % 4]
        place(music, pluck(note(nm), 0.7, bright=0.6), again + e * BEAT / 2, gain=0.22 * (1 - 0.5 * e / eighths), pan=-0.4 + 0.8 * (e % 2))
    for k in range(int((T.CLOSE[0] - again) / BEAT) + 1):
        hat = highpass(rng.standard_normal(int(0.06 * SR)), 7000) * np.exp(-secs(int(0.06 * SR)) * 70)
        place(music, hat, again + k * BEAT + BEAT / 2, gain=0.07, pan=0.35)
    # The iris closes on G and the wordmark lands on D: a warm close. The lemon's motif again, fuller,
    # and the chord held to the last frame.
    place(music, pad([note(n) for n in ('G3', 'B3', 'D4', 'A4')], T.seconds(T.WORDMARK - 8 - T.CLOSE[0]) + 0.4, cutoff=2600,
                     attack=0.5, release=0.4), T.CLOSE[0], gain=2.4)
    place(music, lowpass(pluck(note('G2'), 1.4, bright=0.3, decay=0.999), 500), T.CLOSE[0], gain=0.5)
    for i, (nm, off) in enumerate((('D5', 0), ('A5', 3), ('F#5', 6), ('D6', 10))):
        place(music, pluck(note(nm), 3.0, bright=0.8), T.WORDMARK - 8 + off, gain=0.55 - 0.05 * i, pan=-0.3 + 0.2 * i)
    place(music, pad(d_add9, T.seconds(T.FRAMES - T.WORDMARK + 8) + 0.5, cutoff=3000, attack=0.15, release=0.1), T.WORDMARK - 8, gain=2.6)
    place(music, lowpass(pluck(note('D2'), 3.2, bright=0.3, decay=0.9997), 500), T.WORDMARK - 8, gain=0.6)
    place(music, sub_drop(3.0, 55, 30), T.WORDMARK - 2, gain=0.5)
    # The score ducks under each kick and comes back within a beat, so the pulse breathes.
    duck = np.ones(N)
    for frame, level in kicks:
        i = at(frame)
        n = min(int(0.5 * SR), N - i)
        duck[i:i + n] *= 1 - 0.34 * level * np.exp(-secs(n) / 0.11)
    music = music * duck[:, None] + drums
    # Fade to silence on the last frames.
    tail = np.ones(N)
    a = at(T.FRAMES - 16)
    tail[a:] = np.linspace(1, 0, N - a) ** 2
    return reverb(music, 2.6, mix=0.24) * tail[:, None]


def effects():
    fx = np.zeros((N, 2))
    # The lens out of the dark: a thin air that goes round with the light on its rind, and a glassy tone.
    s0, s1 = T.SHEEN
    air = whoosh(T.seconds(s1 - s0 + 8), 1800, 7000, q=2.5, shape=lambda p: np.sin(np.pi * np.clip(p * 1.1, 0, 1)) ** 2)
    pan = np.linspace(-0.8, 0.8, len(air))
    air[:, 0] *= np.cos((pan + 1) * np.pi / 4) * 1.4
    air[:, 1] *= np.sin((pan + 1) * np.pi / 4) * 1.4
    place(fx, air, s0, gain=0.3)
    place(fx, chime(note('A6'), 2.4, 0.6), (s0 + s1) / 2, gain=0.16, pan=0.2)
    # Its blades closing: a soft mechanical turn, with a detent at each fifth of the way, and the
    # last as they seat at the lemon's opening.
    i0, i1 = T.IRIS
    turn = whoosh(T.seconds(i1 - i0), 220, 900, q=1.4, shape=lambda p: np.sin(np.pi * p) ** 1.5)
    place(fx, turn, i0, gain=0.22)
    # smoother(p) = k: where the blades are a fifth, two fifths... of the way closed.
    ps = np.linspace(0, 1, 2001)
    sm = ps ** 3 * (ps * (ps * 6 - 15) + 10)
    for i, k in enumerate((0.2, 0.4, 0.6, 0.8, 1.0)):
        p = ps[min(np.searchsorted(sm, k - 1e-6), len(ps) - 1)] if k < 1 else 1.0
        f = i0 + p * (i1 - i0) - (5 if k == 1.0 else 0)
        place(fx, click(0.7 + 0.08 * i, 0.6 + 0.1 * i), f, gain=0.26 + 0.05 * i, pan=0.08 * (i - 2))
    # Light crossing the lemon's face, here and on the end card: a breath of air, very high.
    for a0, pan0 in ((T.TING - 6, -0.5), (T.CLOSE[1] - 2, -0.5)):
        sh = whoosh(T.seconds(26), 5200, 11000, q=2.6, shape=lambda p: np.sin(np.pi * p) ** 2)
        pan = np.linspace(pan0, -pan0, len(sh))
        sh[:, 0] *= np.cos((pan + 1) * np.pi / 4) * 1.4
        sh[:, 1] *= np.sin((pan + 1) * np.pi / 4) * 1.4
        place(fx, sh, a0, gain=0.10)
    # The leaf: a soft brush.
    place(fx, whoosh(0.6, 900, 2600, q=1.0), T.LEAF[0], gain=0.12, pan=0.5)
    # Open, through: a rush that builds to the world's arrival, and the low hit there.
    o0, arrive = T.OPEN[0], T.THROUGH[1]
    rush = whoosh(T.seconds(arrive - o0 + 2), 180, 5200, q=0.9, shape=lambda p: p ** 2.2 * (1 - np.clip((p - 0.96) / 0.04, 0, 1)))
    place(fx, rush, o0, gain=0.55)
    place(fx, click(0.8, 1.0), o0, gain=0.35)
    place(fx, sub_drop(2.6, 70, 32), arrive, gain=0.9)
    place(fx, whoosh(1.4, 4000, 300, q=0.8, shape=lambda p: np.exp(-p * 4) * np.clip(p * 30, 0, 1)), arrive, gain=0.35)
    # The mountains: wind, from the world's arrival to the turn.
    w0 = arrive - 4
    w = stereo_noise(at(T.TURN[1] + 20) - at(w0))
    w = np.stack([stft_filter(w[:, c], lambda tt, f: 1 / np.sqrt(1 + (f / (500 + 250 * math.sin(tt * 1.3 + c))) ** 4)) for c in (0, 1)], 1)
    span = len(w) / SR
    tt = secs(len(w))
    w *= (np.clip(tt / 0.6, 0, 1) * np.clip((span - tt) / 1.2, 0, 1) * (0.75 + 0.25 * np.sin(tt * 0.9)))[:, None]
    place(fx, w, w0, gain=0.12)
    # The shot.
    place(fx, shutter(), T.BLINK - 0.5, gain=0.75)
    place(fx, chime(note('E6'), 0.5, 0.3), T.LAST_SHOT, gain=0.12, pan=0.4)
    # The turn, and the shot opening into its conversation.
    place(fx, whoosh(T.seconds(T.TURN[1] - T.TURN[0]), 400, 1600, q=1.1), T.TURN[0], gain=0.3)
    place(fx, whoosh(0.5, 1200, 5000, q=1.4), T.ZOOM[0], gain=0.12)
    place(fx, key_tap(3), T.FOCUS, gain=0.2, pan=0.2)
    # Typing, each key as it lands.
    for i, f in enumerate(T.TYPED):
        place(fx, key_tap(i), f, gain=0.16 + 0.03 * math.sin(i * 2.1), pan=0.15 + 0.1 * math.sin(i))
    # Sent.
    place(fx, whoosh(0.45, 600, 4200, q=1.6, shape=lambda p: np.sin(np.pi * p) ** 2 * (1 - p)), T.SEND, gain=0.3)
    # At work: a soft tick with the spinner, and a chime as each step lands.
    for f in range(T.TURN_STARTS + 4, T.DONE, 10):
        place(fx, click(0.25, 0.0), f, gain=0.05)
    place(fx, chime(note('A5'), 1.6), T.STEP1, gain=0.16, pan=0.2)
    place(fx, chime(note('C#6'), 1.6), T.STEP2, gain=0.16, pan=0.25)
    place(fx, chime(note('D6'), 2.4) + chime(note('A6'), 2.4) * 0.5, T.DONE, gain=0.2)
    # Into the photo; before, after.
    place(fx, whoosh(T.seconds(T.REVEAL[1] - T.REVEAL[0] + 4), 250, 3800, q=0.9, shape=lambda p: p ** 2 * (1 - np.clip((p - 0.9) / 0.1, 0, 1))),
          T.REVEAL[0], gain=0.4)
    place(fx, sub_drop(1.8, 60, 34), T.REVEAL[1], gain=0.45)
    # The line, quickly from the right, then slowly from the left.
    for (a0, a1), (p0, p1), g in ((T.TO_BEFORE, (0.7, -0.7), 0.16), (T.TO_AFTER, (-0.7, 0.7), 0.13)):
        sw = whoosh(T.seconds(a1 - a0), 1500, 6000, q=2.0, shape=lambda p: np.sin(np.pi * p) ** 1.5)
        pan = np.linspace(p0, p1, len(sw))
        sw[:, 0] *= np.cos((pan + 1) * np.pi / 4) * 1.4
        sw[:, 1] *= np.sin((pan + 1) * np.pi / 4) * 1.4
        place(fx, sw, a0, gain=g)
    # The iris closes into the lemon: the detents again, faster, and its ting.
    place(fx, whoosh(T.seconds(T.CLOSE[1] - T.CLOSE[0]), 5000, 300, q=0.9, shape=lambda p: np.sin(np.pi * p) ** 1.2), T.CLOSE[0], gain=0.4)
    for i, f in enumerate(range(T.CLOSE[1] - 14, T.CLOSE[1] + 1, 4)):
        place(fx, click(0.9, 0.6), f, gain=0.3 + 0.04 * i)
    place(fx, chime(note('D7'), 2.5, 0.7), T.CLOSE[1], gain=0.18)
    return fx


def write(path, x):
    pcm = np.clip(x, -1, 1)
    data = (pcm * (2 ** 23 - 1)).astype(np.int32)
    raw = np.zeros((len(data), 2, 3), np.uint8)
    for c in range(2):
        v = data[:, c].astype(np.int64) & 0xFFFFFF
        raw[:, c, 0], raw[:, c, 1], raw[:, c, 2] = v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF
    with wave.open(path, 'wb') as w:
        w.setnchannels(2)
        w.setsampwidth(3)
        w.setframerate(SR)
        w.writeframes(raw.tobytes())


def main():
    os.makedirs(OUT, exist_ok=True)
    music = score()
    fx = effects()
    # Levels: the effects lead where the picture acts; the score sits under them.
    mix = 0.75 * music + 1.0 * fx
    peak = np.abs(mix).max()
    scale = 0.5 / peak                       # headroom; loudness is set when mastering
    glued = 0.5 * np.tanh(1.6 * mix * scale) / math.tanh(0.8)
    for name, x in (('music', music * 0.75 * scale), ('effects', fx * scale), ('mix', glued)):
        write(os.path.join(OUT, name + '.wav'), x)
    print('%.2f s at %d Hz; peak before scaling %.2f' % (N / SR, SR, peak))


if __name__ == '__main__':
    main()
