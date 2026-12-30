#!/usr/bin/env python3
"""Tor Browser with the tor unikernel's own code behind it: circuits and a
new identity by its control port.

The tor network and the web behind it are played: local.sh starts the
unikernel's test server (unix/regress/muxd of qubes-mirage-tor), whose exits
connect to the web server in this script.
usage: control.py SOCKET GRANTS-DIR DAEMON-LOG OUT-DIR WEB-PORT
"""
import os
import sys
import time

from browsing import Browser, check, finish, web
from fakeproxy import KEYPRESS
from keys import CTRL, KEYS, SHIFT

sock, grants, log, out, port = sys.argv[1:]
web(port)
p = Browser(sock, grants, log)
daemon, until, visit = p.daemon, p.until, p.visit
check("nothing reaches tor before the window is asked for", "muxd" not in daemon())
t = time.monotonic()
p.show()
print(f"     first picture {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
ok = visit("example.com/", "Page example.com/")
print(f"     page {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
check("a page through the unikernel's mux and SOCKS code", ok, p.title)

rows = p.circuit(os.path.join(out, "circuit.png"))
check("circuit display opens", rows > 200, f"{rows} rows changed, see circuit.png")

circuits = daemon().count("circuit built")
p.words(KEYPRESS, 2, 0, 0, 0, SHIFT)
p.chord(CTRL, KEYS["l"])
p.words(KEYPRESS, 3, 0, 0, 0, SHIFT)
check("new circuit for the site", until(lambda: daemon().count("circuit built") > circuits))
p.settle()

check("scripts run on a page without encryption", until(lambda: "with script" in p.title, 5), p.title)
p.new_identity(os.path.join(out, "identity.png"))
check("a new identity reaches tor", until(lambda: "NEWNYM" in daemon()))
check("and another sandbox takes the place of this one", until(lambda: "asks for a new one" in daemon(), 5))
check("which shows a new browser", until(lambda: p.title == "Tor Browser", 60), p.title)
p.settle(2)
check("that works", visit("example.com/new", "Page example.com/new"), p.title)
p.png(os.path.join(out, "new.png"))

q = Browser(sock, grants, log, 1)  # another qube, with pages of its own
t = time.monotonic()
q.show(safer=True)
check("a window at level Safer says that it starts", q.until(lambda: q.title.startswith("Starting"), 20), q.title)
check("and has a browser", q.until(lambda: q.title == "Tor Browser", 60), q.title)
print(f"     {(time.monotonic() - t) * 1000:.0f} ms after ACTIVATE")
q.settle(2)
check("a page there", q.visit("example.com/safer", "Page example.com/safer"), q.title)
q.settle(2)
check("whose scripts do not run", "with script" not in q.title, q.title)
q.png(os.path.join(out, "safer.png"))
q.new_identity(os.path.join(out, "safer-identity.png"))
check("a new identity there", q.until(lambda: daemon().count("asks for a new one") == 2), daemon().count("asks for a new one"))
q.until(lambda: q.title.startswith("Starting"), 60)
q.until(lambda: q.title == "Tor Browser", 60)
q.settle(2)
check("is at level Safer again", q.visit("example.com/again", "Page example.com/again") and not q.until(lambda: "with script" in q.title, 3), q.title)
q.png(os.path.join(out, "safer-again.png"))
q.close()
p.close()
finish()
