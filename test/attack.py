#!/usr/bin/env python3
"""What the parts of the backend may do, and what happens when a sandbox is
ended by its filter: no new browsers, a warning in the others, and an end for
all when those are closed. Without Xen; the session is qtb-pattern.

usage: attack.py SOCKET GRANTS-DIR LOG OVER-FILE
"""
import glob
import os
import re
import signal
import struct
import sys
import time

from fakeproxy import BUSY, CLOSE, SHMIMAGE, WMNAME, Closed, Proxy

sock, grants, log, over = sys.argv[1:]
failed = 0


def check(name, ok, note=""):
    global failed
    failed += not ok
    print(f"{'ok  ' if ok else 'FAIL'} {name}{f': {note}' if note != '' else ''}", flush=True)


def until(test, timeout=10):
    end = time.monotonic() + timeout
    while not (r := test()) and time.monotonic() < end:
        time.sleep(0.05)
    return r


def text():
    with open(log, encoding="utf-8", errors="replace") as f:
        return f.read()


def processes(pattern):
    """{pid: command line} of those below the test's own gvpoold"""
    found = {}
    for d in glob.glob("/proc/[0-9]*"):
        try:
            with open(d + "/cmdline", "rb") as f:
                words = f.read().decode(errors="replace").split("\0")[:-1]
        except OSError:
            continue
        if words and re.search(pattern, " ".join(words)) and words[0] not in ("python3", "timeout"):
            found[int(d[6:])] = words
    return found


def status(pid):
    with open(f"/proc/{pid}/status", encoding="ascii") as f:
        return dict(line.rstrip("\n").split(":\t", 1) for line in f if ":\t" in line)


def writable(pid):
    """mount points that are not read-only"""
    with open(f"/proc/{pid}/mountinfo", encoding="utf-8") as f:
        return sorted(line.split()[4] for line in f if "rw" in line.split()[5].split(","))


def window(domid):
    p = Proxy(sock, grants, domid)
    p.activate()
    p.wait(SHMIMAGE, 60)
    p.settle(0.3, 5)
    return p


def closed(p, timeout=10):
    try:
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            p.recv(1)
    except Closed:
        return True
    return False


run = os.path.dirname(sock)
daemon = [pid for pid, w in processes(re.escape(run)).items() if w[1:2] == ["--screen"] and w[0].endswith("gvpoold")]
s = status(daemon[0])
check("gvpoold is not root, and may only change users and end processes", s["Uid"].split()[0] != "0" and int(s["CapBnd"], 16) == int(s["CapEff"], 16) == 0xe0, f"{s['Uid'].split()[0]} {s['CapEff']}")
one, two = window(1), window(2)
until(lambda: "session 3 ready" in text())

relays = processes(r"^\S+ relay \d+x\d+ " + re.escape(run))
check("a relay for each window", len(relays) == 2, len(relays))
users = set()
for pid in relays:
    s = status(pid)
    users.add(s["Uid"].split()[0])
    check("  no rights, a filter", s["CapEff"].strip("0") == s["CapPrm"].strip("0") == "" and s["Seccomp"] == "2" and s["NoNewPrivs"] == "1",
          f"{s['CapEff']} {s['Seccomp']} {s['NoNewPrivs']}")
    check("  its user is nobody else", int(s["Uid"].split()[0]) >= 0x60000000 and s["Groups"].strip() == "", s["Uid"].split()[0])
    check("  sees no file", os.listdir(f"/proc/{pid}/root/") == [])
    check("  writes to none", writable(pid) == [], writable(pid))
    check("  no network", os.readlink(f"/proc/{pid}/ns/net") != os.readlink("/proc/self/ns/net"))
check("each has its own user", len(users) == 2)

ours = {str(pid) for pid in processes(re.escape(run))}
parts = {pid: w for pid, w in processes(re.escape(run) + r"|^runsc-sandbox|^runsc-gofer").items() if pid not in relays and "relay" not in w and w[1:2] != ["--screen"] and status(pid)["PPid"] in ours}
check("three sandboxes and no helpers", sorted(w[0].rpartition("/")[2] for w in parts.values()) == ["runsc"] * 3 + ["runsc-sandbox"] * 3, [w[0] for w in parts.values()])
for pid, w in parts.items():
    uid = int(status(pid)["Uid"].split()[0])
    left = [m for m in writable(pid) if not re.search(r"/proc$|/run/session-\d+/runsc|^/$" if w[0] != "runsc-sandbox" else r"/proc$|^/$|/run/session-\d+/runsc|^/proc|^/etc|^/tmp", m)]
    check(f"{w[0].rpartition('/')[2]} is no user of the qube and writes to none of its files", 1048576 <= uid < 0x60000000 and not left, f"{uid} {left}")


def sandbox(n):
    return next((pid for pid in processes(r"^runsc-sandbox .*gvp-%d$" % n) if status(pid)["PPid"] in {str(p) for p in processes(re.escape(run))}), None)


# A window that is closed is no attack.
three = window(3)
until(lambda: "session 4 ready" in text() or "at most" in text(), 1)
three.send(CLOSE)
check("a closed window ends", closed(three))
until(lambda: "session 3 over" in text())
check("and that is no alarm", "ALARM" not in text())

until(lambda: "session 4 ready" in text())
os.kill(sandbox(2), signal.SIGSYS)
check("a sandbox that its filter ends closes its window", closed(two))
check("gvpoold takes it for an attack", bool(until(lambda: "ALARM" in text())))
one.wait(WMNAME, 10, lambda b: b.startswith(b"CLOSE THIS"))
check("the other window says so", one.title.startswith("CLOSE THIS: another browser was attacked - "), one.title)
check("the waiting one is gone", bool(until(lambda: sandbox(4) is None)))
late = Proxy(sock, grants, 5)
late.activate()
check("there is no new one", late.wait(BUSY, 10) == struct.pack("<I", 1))
late.close()
one.resize(900, 700)
one.settle(0.5, 5)
check("the other one goes on", one.size == (900, 700), one.size)
check("the qube stays until then", not os.path.exists(over))
one.close()
until(lambda: os.path.exists(over) and os.path.getsize(over))
with open(over, encoding="ascii") as f:
    check("and is given up after that", f.read().strip() == "75")
sys.exit(failed > 0)
