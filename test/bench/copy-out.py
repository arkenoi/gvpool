"""In dom0: the service qubes.Filecopy, for what a browser sends out.

The first call ends without an answer in the middle of the file, as when the
other qube is killed. The next one takes the file and notes its checksum in
/run/bench/copy-out.txt.
"""
import os
import struct
import sys
import time
import zlib

first = "/run/bench/copy-out.first"
begin = time.monotonic()


class Input:
    """Standard input; notes when how much of it has come."""

    def __init__(self):
        self.total, self.noted, self.log = 0, 0, open("/run/bench/copy-out.log", "a", buffering=1)
        self.note("called")

    def note(self, what):
        self.log.write(f"{os.getpid()} {time.monotonic() - begin:.2f} s: {what}\n")

    def read(self, n):
        data = b""
        while len(data) < n:
            d = os.read(0, n - len(data))
            if not d:
                self.note(f"end after {self.total} bytes")
                break
            data += d
            self.total += len(d)
            if self.total - self.noted >= 32768 or self.total < 2000:
                self.noted = self.total
                self.note(f"{self.total} bytes")
        return data


inp = Input()
got = inp.read(32)
if not os.path.exists(first):
    open(first, "w").close()
    inp.read(200000)
    sys.exit(1)
name_len, mode, size = struct.unpack("<2IQ", got[:16])
name = inp.read(name_len)
data = inp.read(size)
end = inp.read(32)
got += name + data + end
with open("/run/bench/copy-out.txt", "w") as f:
    f.write(f"{name.rstrip(bytes(1)).decode()} {len(data)} {zlib.crc32(data)} {end == bytes(32)}")
sys.stdout.buffer.write(struct.pack("<2IQ", 0, 0, zlib.crc32(got)))
sys.stdout.flush()
