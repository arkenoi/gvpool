#!/usr/bin/env python3
"""Resizes a session many times and compares every picture, without Xen.

The session runs qtb-pattern (see bench/mk-image.sh), which paints once and
then keeps still: an update that gets lost stays lost, which a browser with
its blinking caret would hide.

usage: pattern.py SOCKET GRANTS-DIR [COUNT]
"""
import os
import random
import sys
import time

from fakeproxy import CONFIGURE, SHMIMAGE, WMNAME, Proxy

COLS, ROWS = 8, 6
PALETTE = [0xE6194B, 0x3CB44B, 0xFFE119, 0x4363D8, 0xF58231, 0x911EB4, 0x42D4F4, 0xF032E6]


def wrong(p, keys=0, buttons=0):
    """cells of pattern.h that are not as they should be"""
    w, h = p.size
    rows, bad = p.pixels(), []
    for r in range(ROWS):
        for c in range(COLS):
            n = {(0, 0): keys, (ROWS - 1, COLS - 1): buttons}.get((r, c), c + 3 * r + 2)
            want = PALETTE[n % 8].to_bytes(3, "little")
            x0, x1, y0, y1 = c * w // COLS, (c + 1) * w // COLS - 1, r * h // ROWS, (r + 1) * h // ROWS - 1
            if any(rows[y][x * 4:x * 4 + 3] != want for y in (y0, (y0 + y1) // 2, y1) for x in (x0, (x0 + x1) // 2, x1)):
                bad.append((c, r))
    return bad


def settled(p, timeout=1.0):
    end = time.monotonic() + timeout
    while (bad := wrong(p)) and time.monotonic() < end:
        p.recv(0.02)
    return bad


sock, grants = sys.argv[1:3]
count = int(sys.argv[3]) if len(sys.argv) > 3 else 200
random.seed(1)
failed = False
# at level Safer the browser is started again before anybody sees it
for safer in True, False:
    p = Proxy(sock, grants, os.getpid())
    p.activate(safer=safer)
    p.wait(SHMIMAGE, 60)
    if safer:
        p.wait(WMNAME, 20, lambda _: p.title.startswith("Starting"))
        p.wait(WMNAME, 20, lambda _: p.title == "Tor Browser")
    bad = bool(settled(p, 5))
    print("first picture", "at level Safer" if safer else "", "WRONG" if bad else "ok")
    failed |= bad
    if safer:
        p.close()
lost = 0
for i in range(count):
    size = random.randint(300, p.w), random.randint(200, p.h)
    p.resize(*size)
    p.wait(CONFIGURE, 5)
    if bad := settled(p):
        lost += 1
        if lost <= 3:
            print(f"  {i}: {size[0]}x{size[1]}: {len(bad)} of {COLS * ROWS} cells wrong, first {bad[0]}")
print(f"{count} resizes, {lost} with a wrong picture")
sys.exit(failed or lost > 0)
