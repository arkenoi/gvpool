#!/usr/bin/env python3
"""A stand-in for the proxy qube and dom0, for tests without Xen.

Connects to gvpoold's socket, "grants" a file instead of pages and speaks the
bridge's side of the protocol. gvpoold must run with --fake-grants DIR.
"""
import os
import select
import socket
import struct
import sys
import time
import zlib

KEYPRESS, BUTTON, MOTION, CROSSING, FOCUS = 124, 125, 126, 127, 128
CONFIGURE, SHMIMAGE, CLOSE = 134, 136, 137
CLIPBOARD_REQ, CLIPBOARD_DATA, WMNAME, KEYMAP_NOTIFY = 139, 140, 141, 142
WINDOW_FLAGS, CURSOR = 145, 148
ACTIVATE, SAFER, RENEW, HELLO, GRANTS, BUSY = 0x2002, 0x2003, 0x2004, 0x3001, 0x3002, 0x3003
IN_BEGIN, IN_DATA, IN_ACK, IN_REPLY = 0x4001, 0x4002, 0x4003, 0x4004
OUT_BEGIN, OUT_DATA, OUT_ACK, OUT_REPLY = 0x4011, 0x4012, 0x4013, 0x4014


class Closed(Exception):
    pass


class Proxy:
    def __init__(self, sock, grants, domid):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(sock)
        self.buf = b""
        self.log = []          # (time, type, body)
        self.size = None
        self.title = ""
        ty, body = self.recv(10)
        assert ty == HELLO, ty
        version, self.w, self.h = struct.unpack("<3I", body)
        assert version == 2
        self.path = os.path.join(grants, str(domid))
        self.pages = (self.w * self.h * 4 + 4095) // 4096
        with open(self.path, "wb") as f:
            f.truncate(self.pages * 4096)
        os.chmod(self.path, 0o666)      # gvpoold is another user
        self.send(GRANTS, struct.pack(f"<{self.pages + 1}I", domid, *range(self.pages)))

    def send(self, ty, body=b""):
        self.s.sendall(struct.pack("<3I", ty, 1, len(body)) + body)

    def words(self, ty, *w):
        self.send(ty, struct.pack(f"<{len(w)}I", *(v & 0xFFFFFFFF for v in w)))

    def recv(self, timeout):
        """next message, or None after timeout"""
        end = time.monotonic() + timeout
        while True:
            if len(self.buf) >= 12:
                ty, _, n = struct.unpack("<3I", self.buf[:12])
                if len(self.buf) >= 12 + n:
                    body, self.buf = self.buf[12:12 + n], self.buf[12 + n:]
                    self.log.append((time.monotonic(), ty, body))
                    if ty == CONFIGURE:
                        self.size = struct.unpack("<5I", body)[2:4]
                    elif ty == WMNAME:
                        self.title = body.rstrip(b"\0").decode()
                    return ty, body
            left = end - time.monotonic()
            if left <= 0 or not select.select([self.s], [], [], left)[0]:
                return None
            try:
                d = self.s.recv(65536)
            except ConnectionResetError:
                d = b""
            if not d:
                raise Closed
            self.buf += d

    def wait(self, ty, timeout, test=lambda b: True):
        end = time.monotonic() + timeout
        while (left := end - time.monotonic()) > 0:
            m = self.recv(left)
            if m and m[0] == ty and test(m[1]):
                return m[1]
        raise TimeoutError(f"no message {ty} in {timeout} s")

    def settle(self, quiet=1.0, timeout=30):
        """reads until nothing was painted for `quiet` seconds"""
        end = time.monotonic() + timeout
        while time.monotonic() < end and self.recv(quiet):
            pass

    def activate(self, layout="us++", safer=False):
        if safer:
            self.send(SAFER)
        self.send(ACTIVATE, layout.encode())
        self.focus(True)

    def focus(self, on):
        self.words(FOCUS, 9 if on else 10, 0, 3)

    def key(self, code, state=0):
        self.words(KEYPRESS, 2, 0, 0, state, code)
        self.words(KEYPRESS, 3, 0, 0, state, code)

    def chord(self, mod, code):
        self.words(KEYPRESS, 2, 0, 0, 0, mod)
        self.key(code)
        self.words(KEYPRESS, 3, 0, 0, 0, mod)

    def move(self, x, y):
        self.words(MOTION, x, y, 0, 0)

    def click(self, x, y, button=1):
        self.move(x, y)
        self.words(BUTTON, 4, x, y, 0, button)
        self.words(BUTTON, 5, x, y, 0, button)

    def resize(self, w, h, x=0, y=0):
        self.words(CONFIGURE, x, y, w, h, 0)

    def pixels(self):
        """rows of the window as bytes, 4 per pixel (blue, green, red, unused)"""
        w, h = self.size
        with open(self.path, "rb") as f:
            d = f.read()
        return [d[y * self.w * 4:(y * self.w + w) * 4] for y in range(h)]

    def png(self, out):
        w, h = self.size
        raw = b"".join(b"\0" + b"".join(r[i + 2:i + 3] + r[i + 1:i + 2] + r[i:i + 1] for i in range(0, w * 4, 4)) for r in self.pixels())
        chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
        with open(out, "wb") as f:
            f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">2I5B", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 1)) + chunk(b"IEND", b""))

    def close(self):
        self.s.close()


if __name__ == "__main__":
    p = Proxy(sys.argv[1], sys.argv[2], 7)
    p.activate()
    t = time.monotonic()
    p.wait(SHMIMAGE, 60)
    print(f"first picture after {(time.monotonic() - t) * 1000:.0f} ms, window {p.size}, title {p.title!r}")
    p.settle()
    p.png(sys.argv[3])
