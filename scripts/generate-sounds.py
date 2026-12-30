#!/usr/bin/env python3
"""Run python3 scripts/generate-sounds.py with FFmpeg on PATH to refresh Resources/Sounds."""

# Kenney Impact Sounds (CC0): https://kenney.nl/assets/impact-sounds
# Source mirror: https://github.com/Boyquotes/kenney-impact-sounds-for-godot/tree/999dd16
import array
import math
import random
import re
import subprocess
from functools import lru_cache
from math import exp, pi, sin
from pathlib import Path
from typing import NamedTuple

HERE = Path(__file__).resolve().parent
OUTPUT = HERE.parent / "Resources" / "Sounds"
SAMPLE_RATE = 48000
SAMPLES_PER_MS = SAMPLE_RATE // 1000
FREQUENCIES = {
    "F#5": 739.9888,
    "A5": 880,
    "B5": 987.7666,
    "D6": 1174.6591,
    "E6": 1318.5102,
    "F#6": 1479.9777,
    "A6": 1760,
    "D7": 2349.3181,
}


class Note(NamedTuple):
    pitch: str
    gain: float
    decay_ms: int
    sample: str  # g = glass, w = wood, followed by the sample index.
    soften_ms: int = 0
    felt: bool = False
    early_release: bool = False


class Sound(NamedTuple):
    name: str
    timbre: str
    duration_ms: int
    reflections: float
    attacks_ms: tuple[float, ...]
    notes: tuple[Note, ...]


# Measured intervals between half-amplitude crossings. Leave headroom for the first attack.
PAIR = (6, 6 + 94 + 5 / 6)
TRIPLE = (6, 6 + 93.75, 6 + 173 + 5 / 12)
GLASS = tuple(6 + delay / 1.15 for delay in (0, 57, 164 + 11 / 12, 209 + 2 / 3))

SOUNDS = [
    Sound(
        "Tandem",
        "paired",
        770,
        0.048 * 0.75,
        PAIR,
        (Note("A5", 0.97, 29, "w0"), Note("A5", 1, 35, "w4")),
    ),
    Sound(
        "Pivot",
        "paired",
        810,
        0.038 * 0.75,
        PAIR,
        (Note("A5", 0.66, 28, "g2"), Note("D6", 1, 40, "w2")),
    ),
    Sound(
        "Patter",
        "paired",
        860,
        0.053 * 0.75,
        TRIPLE,
        (
            Note("F#5", 0.91, 27, "w4"),
            Note("A5", 0.48, 22, "g3"),
            Note("A5", 1, 39, "w0"),
        ),
    ),
    Sound(
        "Relay",
        "paired",
        870,
        0.035 * 0.75,
        PAIR,
        (Note("D6", 0.94, 32, "w2"), Note("A5", 1, 37, "w4")),
    ),
    Sound(
        "Petal",
        "clear",
        710,
        0.021,
        TRIPLE,
        (
            Note("D6", 1, 31, "g0"),
            Note("F#6", 0.62, 28, "g3"),
            Note("A6", 0.36, 102, "g1"),
        ),
    ),
    Sound(
        "Lark",
        "clear",
        720,
        0.038,
        TRIPLE,
        (
            Note("A5", 0.78, 28, "g3", 3),
            Note("E6", 0.78, 39, "g1", 3, early_release=True),
            Note("F#6", 0.61, 90, "g2", 3),
        ),
    ),
    Sound(
        "Ripple",
        "clear",
        680,
        0.026,
        TRIPLE,
        (
            Note("B5", 0.82, 39, "g1"),
            Note("D6", 1, 45, "g0"),
            Note("B5", 0.44, 68, "g2"),
        ),
    ),
    Sound(
        "Pearl",
        "clear",
        660,
        0.032,
        PAIR,
        (Note("F#5", 1, 36, "g3", 6, felt=True), Note("F#6", 0.56, 95, "g1")),
    ),
    Sound(
        "Aurora",
        "glass",
        1023,
        0.041 * 0.56,
        GLASS,
        (
            Note("D6", 0.93, 63, "g0"),
            Note("A6", 0.65, 55, "g1"),
            Note("F#6", 0.81, 43, "w4"),
            Note("D7", 0.34, 108, "g2"),
        ),
    ),
    Sound(
        "Skip",
        "glass",
        813,
        0.041 * 0.56,
        GLASS,
        (
            Note("A5", 0.73, 42, "w4"),
            Note("E6", 1, 49, "g2"),
            Note("D6", 0.52, 41, "g3"),
            Note("A6", 0.62, 76, "g1"),
        ),
    ),
    Sound(
        "Vesper",
        "glass",
        913,
        0.047 * 0.56,
        (GLASS[0], GLASS[1], GLASS[3]),
        (
            Note("A6", 0.55, 45, "g3"),
            Note("F#6", 0.73, 54, "g1"),
            Note("D6", 1, 89, "g0"),
        ),
    ),
    Sound(
        "Updraft",
        "glass",
        993,
        0.043 * 0.56,
        GLASS,
        (
            Note("D6", 0.8, 53, "g2"),
            Note("A5", 0.89, 39, "w0"),
            Note("E6", 0.55, 42, "g1"),
            Note("F#6", 0.87, 94, "g3"),
        ),
    ),
]


def room(x, scale):
    delays = [round(i * scale) for i in (337, 521, 733, 907, 1091, 1289, 1487, 1699)]
    lines = [[0.0] * m for m in delays]
    state = [0.0] * 8
    for j, v in enumerate(x):
        for k, m in enumerate(delays):
            state[k] += 0.72 * (lines[k][j % m] - state[k])
        avg = sum(state) * 0.25
        for k, m in enumerate(delays):
            lines[k][j % m] = v * (1 if k % 3 else -1) + 0.71 * (avg - state[k])
        a, b, c, d, e, f, g, h = state
        yield (
            (a + b - c + d - e + f - g - h) * 0.45,
            (a - b + c - d - e - f + g + h) * 0.45,
        )


def integrated_loudness(data):
    s = subprocess.run(
        [
            "ffmpeg",
            "-hide_banner",
            "-f",
            "f32le",
            "-ar",
            str(SAMPLE_RATE),
            "-ac",
            "2",
            "-i",
            "-",
            "-af",
            "ebur128=peak=true",
            "-f",
            "null",
            "-",
        ],
        input=data.tobytes(),
        capture_output=True,
        check=True,
    ).stderr.decode()
    return float(re.findall(r"I:\s+([-\d.]+) LUFS", s)[-1])


def master(data):
    gain = min(0.86 / max(map(abs, data)), 10 ** ((-24.5 - integrated_loudness(data)) / 20))
    # Seed the triangular dither so repeated renders produce identical samples.
    rng = random.Random(len(data))
    return b"".join(
        round(v * 8388607 * gain + rng.random() - rng.random()).to_bytes(3, "little", signed=True)
        for v in data
    )


@lru_cache(None)
def contact(code):
    family = {"w": "wood", "g": "glass"}[code[0]]
    path = HERE / "sound-samples" / f"impact_{family}_light_00{code[1]}.ogg"
    filters = "aresample=48000,highpass=f=120,lowpass=f=9200"
    a = array.array(
        "f",
        subprocess.check_output(
            [
                "ffmpeg",
                "-v",
                "error",
                "-i",
                path,
                "-af",
                filters,
                "-ac",
                "1",
                "-f",
                "f32le",
                "-",
            ]
        ),
    )
    peak = max(map(abs, a))
    i = max(0, next(i for i, v in enumerate(a) if abs(v) > 0.065 * peak) - 16)
    return [
        v / peak * min(1, j / 16) * min(1, (len(a) - i - j - 1) / 300) for j, v in enumerate(a[i : i + 8200])
    ]


def soften(tone, ms):
    y = [v * sin(pi / 2 * min(1, i / (SAMPLES_PER_MS * ms))) ** 2 for i, v in enumerate(tone)]
    peak = max(map(abs, y))
    return [v / peak for v in y]


def felt(tone):
    rng = random.Random(728)
    low = mid = 0.0
    for i in range(864):
        mid += 0.34 * (rng.uniform(-1, 1) - mid)
        low += 0.07 * (mid - low)
        tone[i] += 0.63 * (mid - low) * sin(pi * min(1, i / 864)) ** 0.75 * exp(-i / 270)
    return tone


def strike(f, decay, code, group):
    # Use only the short excitation. The unfiltered sample never reaches the mix.
    a = contact(code)
    center = max(range(len(a)), key=lambda i: abs(a[i]))
    size = 34 if group == "paired" else (71 if code[0] == "w" else 105)
    drive = [
        a[i] * sin(pi * j / size) ** 2
        for j, i in enumerate(
            range(
                max(0, center - size // 2),
                min(len(a), max(0, center - size // 2) + size),
            )
        )
    ]
    tone = [0.0] * int(decay * SAMPLES_PER_MS * 10)
    modes = [(1, 1, decay)]
    if group == "paired":
        brightness = min(1.22, 950 / f)
        modes += [
            (2, 0.79, decay * 0.99),
            (3, 0.096, 16),
            (4, 0.218 * brightness, decay * 0.87),
            (5, 0.126 * brightness, 19),
            (6, 0.129 * brightness, 13),
        ]
    elif group == "clear":
        modes += [(2, 0.185, decay * 0.77), (4, 0.125, 19), (3, 0.082, 13)]
    else:
        modes += [(2, 0.17, decay * 0.75), (2.756, 0.235, 19), (5.406, 0.04, 9)]
    if code[0] == "w":
        modes += [(0.5, 0.21, 10)]
    for ratio, g, d in modes:
        r = exp(-1 / (SAMPLES_PER_MS * d))
        b = 2 * r * math.cos(2 * pi * f * ratio / SAMPLE_RATE)
        y = z = 0.0
        v = []
        for i in range(min(len(tone), int(d * 480))):
            y, z = b * y - r * r * z + (drive[i] if i < len(drive) else 0), y
            v.append(y)
        if group == "glass" or (group == "paired" and ratio >= 4):
            # Start every mode after the excitation has finished, with one common contact envelope.
            v = v[size:]
            scale = g / max(map(abs, v))
            ramp = 74 if group == "glass" else 105
            for i, val in enumerate(v):
                tone[i] += val * scale * sin(pi / 2 * min(1, i / ramp)) ** 2
            continue
        scale = g / max(max(map(abs, v[len(drive) :])), 0.34 * max(map(abs, v)))
        for i, val in enumerate(v):
            tone[i] += val * scale
    peak = max(map(abs, tone))
    return [v / peak for v in tone]


def attack_delay_ms(tone, f):
    ms = 10
    x = [0.0] * (ms * SAMPLES_PER_MS) + tone
    # Hann-windowed amplitude at the note frequency, sampled every 1/12 ms.
    n = 240
    w = [math.sin(math.pi * i / n) ** 2 for i in range(n)]
    c = [w[i] * math.cos(2 * math.pi * f * i / SAMPLE_RATE) for i in range(n)]
    s = [w[i] * math.sin(2 * math.pi * f * i / SAMPLE_RATE) for i in range(n)]
    env = []
    for k in range(round(ms * SAMPLES_PER_MS) - 432, round(ms * SAMPLES_PER_MS) + 720, 4):
        a = x[max(0, k - 120) : k + 120] if k + 120 > 0 else []
        y = [0.0] * (n - len(a)) + list(a)
        env.append(math.hypot(sum(map(float.__mul__, c, y)), sum(map(float.__mul__, s, y))))
    base = sum(env[:40]) / 40
    peak = max(env)
    target = base + 0.5 * (peak - base)
    idx = next(i for i, v in enumerate(env) if v >= target)
    return (round(ms * SAMPLES_PER_MS) - 432 + 4 * idx) / SAMPLES_PER_MS - ms


def cosine_fade(u):
    return math.cos(pi / 2 * min(1, u)) ** 2


def ambience(x, out, times, level, paired):
    # Diffuse the reflections before widening them. The direct sound stays centered.
    n = len(x)

    def diffuse(signal, delays):
        for delay in delays:
            z = [0.0] * delay
            for i, v in enumerate(signal):
                k = i % delay
                y = z[k] - 0.63 * v
                z[k] = v + 0.63 * y
                signal[i] = y
        return signal

    response = room(diffuse(list(x), [167, 239, 359, 443]), 1.42)
    left, right = map(list, zip(*response))
    diffuse(left, [137, 277, 619])
    diffuse(right, [191, 331, 541])
    # Reduce reflections around subsequent attacks, leaving the gaps open.
    mask = [1.0] * n
    for ms in times:
        center = round(ms * SAMPLES_PER_MS)
        for i in range(max(0, center - 624), min(n, center + 1248)):
            u = (i - center) / (624 if i < center else 1248)
            mask[i] = 1 - 0.8 * math.cos(pi * u / 2) ** 2
    for channel in (left, right):
        low = high = 0.0
        for i, v in enumerate(channel):
            low += 0.029 * (v - low)
            high += 0.48 * (v - low - high)
            channel[i] = high
    # Balance stereo width across pitches while keeping some room tone in mono.
    pre = round(0.009 * SAMPLE_RATE)
    mids = []
    sides = []
    for i in range(n - pre):
        mids.append((left[i] + right[i]) * mask[i + pre])
        sides.append((left[i] - right[i]) * mask[i + pre])
    energy = sum(v * v for v in x) * 10 ** (level / 10)
    mg = math.sqrt((0.54 if paired else 0.34) * energy / sum(v * v for v in mids))
    sg = math.sqrt((0.46 if paired else 0.66) * energy / sum(v * v for v in sides))
    for i, (m, s) in enumerate(zip(mids, sides), pre):
        out[2 * i] += mg * m + sg * s
        out[2 * i + 1] += mg * m - sg * s


def render(sound):
    n = sound.duration_ms * SAMPLES_PER_MS
    x = [0.0] * n
    side = [0.0] * n
    times = sound.attacks_ms
    if len(times) != len(sound.notes):
        raise ValueError(f"{sound.name}: expected one attack per note")
    for j, note in enumerate(sound.notes):
        frequency = FREQUENCIES[note.pitch]
        tone = strike(frequency, note.decay_ms, note.sample, sound.timbre)
        if note.soften_ms:
            tone = soften(tone, note.soften_ms)
        if note.felt:
            tone = felt(tone)
        rise = attack_delay_ms(tone, frequency)
        onset = round((times[j] - rise) * SAMPLES_PER_MS)
        if not 0 <= onset < n:
            raise ValueError(f"{sound.name}: attack outside clip")
        # Duck the preceding resonance where the following note would be masked.
        if j + 1 < len(times) and (sound.timbre == "glass" or note.early_release):
            lead, fade, floor = (0, 960, 0.24) if sound.timbre == "glass" else (480, 1440, 0.055)
            start = round(times[j + 1] * SAMPLES_PER_MS) - onset - lead - fade
            for k in range(max(0, start), len(tone)):
                tone[k] *= floor + (1 - floor) * cosine_fade((k - start) / fade)
        pan = 0.045 * (-1) ** j
        for i, a in enumerate(tone[: n - onset]):
            x[onset + i] += note.gain * a
            side[onset + i] += note.gain * a * pan
    out = array.array("f")
    for j, (left, right) in enumerate(room(x, 0.94)):
        out.extend(
            (
                x[j] + side[j] + sound.reflections * left,
                x[j] - side[j] + sound.reflections * right,
            )
        )
    ambience(
        x,
        out,
        times,
        -22.5 if sound.timbre == "glass" else -22,
        sound.timbre == "paired",
    )
    for i in range(min(4000, n)):
        a = sin(pi * i / 8000) ** 2
        out[-2 * i - 1] *= a
        out[-2 * i - 2] *= a
    return master(out)


if __name__ == "__main__":
    # The bundler includes every AIFF, including leftovers from a renamed sound.
    expected = {f"{sound.name}.aiff" for sound in SOUNDS}
    stale = sorted(path.name for path in OUTPUT.glob("*.aiff") if path.name not in expected)
    if stale:
        raise SystemExit(f"{OUTPUT}: remove or move unlisted sounds before rendering: {', '.join(stale)}")
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for sound in SOUNDS:
        path = OUTPUT / f"{sound.name}.aiff"
        subprocess.run(
            [
                "ffmpeg",
                "-v",
                "error",
                "-y",
                "-f",
                "s24le",
                "-ar",
                str(SAMPLE_RATE),
                "-ac",
                "2",
                "-i",
                "-",
                "-c:a",
                "pcm_s24be",
                path,
            ],
            input=render(sound),
            check=True,
        )
        print(path.name)
