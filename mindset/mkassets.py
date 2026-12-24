#!/usr/bin/env python3
"""Generate the Mindset port's data files from the Amiga sources.

  mkassets.py <outdir>

ball.bin   The static ball picture: 140 x 100 pixels, 4 bits per pixel, high
           nibble left. The pixel values are those of the Amiga's bitplanes 1-4:
           0 clear, 1 shadow, 2-15 the fourteen cycled stripe colours. Pixel
           (0,0) is Amiga bitmap position (BALL_X0, BALL_Y0).
floor.bin  boing.samples resampled for the Mindset's sound processor: unsigned
wall.bin   8-bit, low-passed, at the floor and wall pitches and volumes.
assets.inc Sizes and timer counts for boing.asm.

Everything is derived from src/globe.s, src/main.s, src/runtime.s and
src/assets/boing.samples; only the Python standard library is needed.
"""
import math
import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ---------------------------------------------------------------- the ball
BALL_X0, BALL_Y0, BALL_W, BALL_H = 104, 5, 140, 100
YOFF = -45                      # _yoff, set in _draw_globe


def sine_table():
    """The 65-entry quarter-wave table Sine6 in src/runtime.s."""
    src = open(os.path.join(ROOT, 'src/runtime.s')).read()
    body = src[src.index('\nSine6 '):]
    body = body[:body.index(';====')]
    words = []
    for line in body.splitlines():
        m = re.match(r'(?:Sine6)?\s+dc\.w\s+(\S+)', line)
        if m:
            words += [int(w.replace('$', '0x'), 0) for w in m.group(1).split(',')]
    assert len(words) == 65, len(words)
    return words


SINE = sine_table()


def s16(v):
    v &= 0xFFFF
    return v - 0x10000 if v & 0x8000 else v


def sine16(a):
    """_Sine16: 0x4000 = 90 degrees, result scaled by 0x7FFF."""
    a &= 0xFFFF
    sign = 1
    if a & 0x8000:
        sign, a = -1, a & 0x7FFF
    if a >= 0x4000:
        a = 0x8000 - a
    i, frac = a >> 8, a & 0xFF
    v = SINE[i]
    if frac:
        v += ((SINE[i + 1] - v) * frac) >> 8
    return sign * v


def globe():
    """_init_globe plus the projection loop of _draw_globe."""
    g = {}
    for lat in range(9):
        a = lat * 32767 // 8
        sin_lat, cos_lat = sine16(a), sine16(a + 0x4000)
        for lon in range(56):
            b = lon * 32767 // 56
            x = s16((sin_lat * sine16(b + 0x4000)) >> 16)
            y = s16(cos_lat >> 1)
            px = 160 + (((y >> 1) + x * 2 - (x >> 2) - (x >> 4)) >> 9)
            py = 100 + YOFF - (((y >> 1) + y - (y >> 4) - (x >> 1)) >> 9)
            g[lat, lon] = (x, px, py, ((lat & 1) * 7 + lon) % 14 + 2)
    return g


def fill(img, pts, colour):
    """Fill a convex polygon, edges included, as AreaEnd does."""
    lo, hi = {}, {}
    for (x0, y0), (x1, y1) in zip(pts, pts[1:] + pts[:1]):
        dx, dy = abs(x1 - x0), abs(y1 - y0)
        sx, sy = (1 if x1 >= x0 else -1), (1 if y1 >= y0 else -1)
        err = dx - dy
        while True:
            lo[y0] = min(lo.get(y0, x0), x0)
            hi[y0] = max(hi.get(y0, x0), x0)
            if (x0, y0) == (x1, y1):
                break
            e2 = 2 * err
            if e2 > -dy:
                err -= dy
                x0 += sx
            if e2 < dx:
                err += dx
                y0 += sy
    for y in lo:
        for x in range(lo[y], hi[y] + 1):
            img[y][x] = colour


def ball_bitmap():
    """The Amiga bitmap (336 x 216, planes 1-4) after _draw_globe."""
    img = [[0] * 336 for _ in range(216)]
    rot = 12 * 2 * math.pi / 360
    fill(img, [(int(55 * math.cos(rot + i * math.pi / 8) + 185),
                int(55 * math.sin(rot + i * math.pi / 8) / 1.1 + YOFF + 100))
               for i in range(16)], 1)
    g = globe()
    for lat in range(8):
        for lon in range(55):
            a, b = g[lat, lon], g[lat + 1, lon]
            b2, a2 = g[lat + 1, lon + 1], g[lat, lon + 1]
            front = b[0] > b2[0] if lat < 7 else a[0] > a2[0]
            if front:
                fill(img, [a[1:3], b[1:3], b2[1:3], a2[1:3]], a[3])
    return img


def ball_bin():
    img = ball_bitmap()
    out = bytearray()
    for y, row in enumerate(img):
        for x, v in enumerate(row):
            inside = (BALL_X0 <= x < BALL_X0 + BALL_W
                      and BALL_Y0 <= y < BALL_Y0 + BALL_H)
            assert inside or not v, (x, y)
    for y in range(BALL_Y0, BALL_Y0 + BALL_H):
        r = img[y][BALL_X0:BALL_X0 + BALL_W]
        out += bytes(a << 4 | b for a, b in zip(r[::2], r[1::2]))
    return bytes(out)


def ball_slot(data):
    """Bytes of packed ball words the busiest pixel shift needs (boing.asm)."""
    stride, best = BALL_W // 2, 0
    for shift in range(4):
        words = 0
        for y in range(BALL_H):
            row = data[y * stride:(y + 1) * stride]
            words += len({(x + shift) // 4 for x in range(BALL_W)
                          if (row[x // 2] >> (0 if x & 1 else 4) & 15) >= 2})
        best = max(best, words * 2)
    return (best + 15) & ~15


# --------------------------------------------------------------- the sound
COLOURCLOCK = 3579545           # Paula, NTSC
TIMER_HZ = 6000000 / 4          # 80186 timer clock


def resample(period, volume, target_hz):
    """Return (timer count, unsigned samples) for one Paula period/volume."""
    raw = open(os.path.join(ROOT, 'src/assets/boing.samples'), 'rb').read()[2:]
    pcm = [b - 256 if b & 0x80 else b for b in raw]
    rate = COLOURCLOCK / period
    count = round(TIMER_HZ / (rate / round(rate / target_hz)))
    out_rate = TIMER_HZ / count
    step = rate / out_rate
    fc, half = 0.46 / step, int(8 * step)     # windowed-sinc low-pass
    out = bytearray()
    for n in range(int(len(pcm) / step)):
        c = n * step
        acc = norm = 0.0
        for i in range(math.ceil(c - half), math.floor(c + half) + 1):
            t = i - c
            h = 2 * fc if t == 0 else math.sin(2 * math.pi * fc * t) / (math.pi * t)
            h *= 0.5 + 0.5 * math.cos(math.pi * t / (half + 1))
            norm += h
            if 0 <= i < len(pcm):
                acc += h * pcm[i]
        v = round(acc / norm * volume / 63)
        out.append(max(-128, min(127, v)) + 128)
    # Come to rest on the DAC's mid level so that the end does not click.
    for k in range(1, 65):
        out[-k] = 128 + (out[-k] - 128) * k // 64
    out[-1] = 128
    return count, bytes(out)


def main():
    outdir = sys.argv[1]
    os.makedirs(outdir, exist_ok=True)

    def put(name, data):
        with open(os.path.join(outdir, name), 'wb') as f:
            f.write(data)
    ball = ball_bin()
    put('ball.bin', ball)
    floor_count, floor = resample(255, 63, 7000)
    wall_count, wall = resample(160, 40, 7400)
    put('floor.bin', floor)
    put('wall.bin', wall)
    put('assets.inc', f"""; Generated by mindset/mkassets.py - do not edit.
BALL_X0     equ {BALL_X0}
BALL_Y0     equ {BALL_Y0}
BALL_W      equ {BALL_W}
BALL_H      equ {BALL_H}
BALL_SLOT   equ {ball_slot(ball)}
FLOOR_COUNT equ {floor_count}
WALL_COUNT  equ {wall_count}
""".encode())
    print(f'ball {BALL_W}x{BALL_H}; floor {len(floor)} bytes, timer {floor_count}; '
          f'wall {len(wall)} bytes, timer {wall_count}')


if __name__ == '__main__':
    main()
