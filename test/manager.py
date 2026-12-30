#!/usr/bin/env python3
"""Tests dom0/gvpool-manager with the real qubesadmin
library against a simulated qubesd (fake_qubesd.py).

PYTHONPATH must lead to qubesadmin (qubes-core-admin-client), xcffib, Xlib.
"""
import asyncio
import contextlib
import datetime
import importlib.machinery
import importlib.util
import os
import socketserver
import sys
import tempfile
import threading
import time
import unittest

import qubesadmin
import qubesadmin.config

from fake_qubesd import Qubesd

DOM0 = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dom0")
loader = importlib.machinery.SourceFileLoader("gvpool_manager", os.path.join(DOM0, "gvpool-manager"))
sys.dont_write_bytecode = True
gm = importlib.util.module_from_spec(importlib.util.spec_from_loader("gvpool_manager", loader))
loader.exec_module(gm)


class Qmemman(socketserver.UnixStreamServer):
    """Speaks the protocol of Qubes' qmemman; `free`: MiB for other qubes."""

    class Handler(socketserver.BaseRequestHandler):
        def handle(self):
            request = self.request.recv(1024).decode().strip()
            self.server.requests.append(request)
            self.server.busy = True
            if ":" in request:
                xid, size = map(int, request.split(":"))
                # like the real one: says OK and does nothing for a tenth
                if round(self.server.set.get(xid, 1236) / (size >> 20), 2) > 1.1:
                    self.server.set[xid] = size >> 20
                ok = True
            else:
                ok = int(request) >> 20 <= self.server.free
            self.request.sendall(b"OK\n" if ok else b"FAIL\n")
            self.request.recv(1)
            self.server.busy = False

    def __init__(self, path):
        super().__init__(path, self.Handler)
        self.requests, self.set, self.free, self.busy = [], {}, 100000, False
        threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()


class ManagerTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        d = self.dir.name
        self.calls, self.errors = [], []
        qubesadmin.config.QUBESD_SOCKET = f"{d}/qubesd.sock"
        qubesadmin.config.QUBESD_RECONNECT_DELAY = 0.2
        self.qubesd = Qubesd(f"{d}/qubesd.sock", self.calls)
        self.qubesd.add("gvp-backend", klass="DispVM", gui="")
        self.qubesd.vms["gvp-backend"]["props"].update(memory="1236", maxmem="4220")
        self.qubesd.vms["gvp-backend"]["features"].update(
            {"vm-config.gvp-sessions": "3", "vm-config.gvp-session-mib": "1200", "vm-config.gvp-waiting-mib": "600", "vm-config.gvp-pool": "1"})
        self.qmemman = Qmemman(f"{d}/qmemman.sock")
        gm.QMEMMAN, gm.SHRINK_DELAY, gm.MEMORY_RETRY = f"{d}/qmemman.sock", 0.1, 0.3
        # "xl mem-set XID SIZEm" while qmemman is held, and "xl list XID"
        self.real_root, gm.root = gm.root, self.root
        self.static_max = 1236
        self.told = []
        self.qubesd.add("work", klass="AppVM")
        self.qubesd.serve()
        self.monitors = ["1920 1080 0 0 340 190\n", "1280 1024 1920 0 300 240\n"]
        self.short_life, gm.SHORT_LIFE = gm.SHORT_LIFE, 0
        self.manager_task = None

    async def asyncTearDown(self):
        await self.stop_manager()
        self.qubesd.stop_serving()
        gm.root = self.real_root
        self.qmemman.shutdown()
        self.qmemman.server_close()
        gm.SHORT_LIFE = self.short_life
        self.dir.cleanup()

    def start_manager(self):
        app = qubesadmin.app.QubesLocal()
        self.manager = gm.Manager(app, monitors=lambda: self.monitors)
        self.manager.memory.tell = self.told.append
        self.manager_task = asyncio.ensure_future(self.manager.run())

    async def stop_manager(self):
        if self.manager_task:
            self.manager_task.cancel()
            with contextlib.suppress(asyncio.CancelledError):
                await self.manager_task
            self.manager_task = None

    async def until(self, what, timeout=5):
        end = time.monotonic() + timeout
        while not what():
            if self.manager_task.done():
                self.manager_task.result()
            self.assertLess(time.monotonic(), end, "waited in vain")
            await asyncio.sleep(0.01)

    def state(self):
        return self.qubesd.vms["gvp-backend"]["state"]

    def starts(self):
        return [dest for method, _, dest in self.calls if method == "admin.vm.Start"]

    async def runs(self, starts):
        await self.until(lambda: self.state() == "Running" and len(self.starts()) >= starts)
        self.assertEqual(self.starts(), ["gvp-backend"] * starts)

    async def test_told_the_screen_before_the_start(self):
        self.start_manager()
        await self.runs(1)
        self.assertEqual(self.qubesd.vms["gvp-backend"]["features"]["vm-config.gvp-screen"], "3200x1080")
        names = [m for m, _, d in self.calls if d == "gvp-backend"]
        self.assertLess(names.index("admin.vm.feature.Set"), names.index("admin.vm.Start"))

    async def test_starts_again_with_the_new_screen(self):
        self.start_manager()
        await self.runs(1)
        self.monitors = ["2560 1440 0 0 0 0\n"]
        self.qubesd.stop("gvp-backend")
        await self.runs(2)
        self.assertEqual(self.qubesd.vms["gvp-backend"]["features"]["vm-config.gvp-screen"], "2560x1440")

    async def test_failing_start_is_not_repeated_in_a_loop(self):
        self.qubesd.fail_start = {"gvp-backend"}
        t = time.monotonic()
        self.start_manager()
        await self.until(lambda: len(self.starts()) == 2)
        self.assertGreater(time.monotonic() - t, 0.9)
        self.qubesd.fail_start = set()
        await self.runs(3)

    async def test_leaves_alone_what_runs(self):
        self.qubesd.run(self.qubesd.start("gvp-backend"))
        self.start_manager()
        await self.until(lambda: self.qubesd.listeners)
        await asyncio.sleep(0.2)
        self.assertEqual(self.starts(), [])
        self.qubesd.stop("gvp-backend")
        await self.runs(1)

    async def test_qubesd_restart(self):
        self.start_manager()
        await self.runs(1)
        self.qubesd.stop_serving()
        self.qubesd.vms["gvp-backend"].update(state="Halted", xid=-1)      # nobody hears of it
        self.qubesd.serve()
        await self.runs(2)

    def root(self, program, *args):
        if program == "xenstore-write":
            self.static_max = int(args[1]) >> 10
            return ""
        command, xid, *size = args
        if command == "mem-set":
            mib = int(size[0].rstrip("m"))
            self.assertTrue(self.qmemman.busy)
            self.assertLessEqual(mib, self.static_max)
            self.qmemman.set[int(xid)] = mib
        return f"Name ID Mem VCPUs\ngvp-backend {xid} {self.now()} 4\n"

    def now(self):
        return self.qmemman.set.get(self.qubesd.vms["gvp-backend"]["xid"], 1236)

    async def size(self, mib):
        await self.until(lambda: self.now() == mib)

    def window(self, name, preload=False):
        self.qubesd.add(name, klass="DispVM")
        self.qubesd.vms[name]["props"]["template"] = "fata-morgana"
        self.qubesd.vms[name]["preload"] = preload
        self.qubesd.run(self.qubesd.start(name))

    async def test_memory_follows_the_windows(self):
        idle, one, two, three = 1236, 2436, 3636, 4220
        self.start_manager()
        await self.runs(1)
        await self.size(idle)
        self.window("disp1", preload=True)          # Qubes starts it in advance
        await asyncio.sleep(0.3)
        await self.size(idle)
        self.qubesd.vms["disp1"]["preload"] = False
        self.qubesd.event("disp1", "property-reset:is_preload", name="is_preload")
        await self.size(one)
        self.assertEqual(self.qmemman.requests[-1], str(1200 << 20))     # first the room
        self.window("disp2")
        await self.size(two)
        self.window("disp3")
        await self.size(three)
        self.window("disp4")                        # is told that all are in use
        await asyncio.sleep(0.3)
        await self.size(three)
        self.qubesd.stop("disp4", "disp3", "disp2")
        await self.size(one)
        self.qubesd.stop("disp1")
        await self.size(idle)
        self.qubesd.stop("gvp-backend")             # starts small again
        await self.runs(2)
        await self.size(idle)
        self.assertEqual(self.told, [])

    async def test_restarted_beside_open_windows(self):
        """The backend is as large as an earlier manager has left it."""
        self.qubesd.run(self.qubesd.start("gvp-backend"))
        self.window("disp1")
        self.window("disp2")
        xid = self.qubesd.vms["gvp-backend"]["xid"]
        self.start_manager()                        # it begins with the next await
        idle, one, two = map(self.manager.memory.wanted, range(3))
        self.qmemman.set[xid] = two - 3             # xl's figure is not exact
        await self.until(lambda: self.qubesd.listeners)
        await asyncio.sleep(0.5)
        self.assertEqual(self.qmemman.requests, [])
        self.qubesd.stop("disp2")
        await self.size(one)
        await self.stop_manager()
        self.qubesd.stop("disp1")                   # nobody hears of it
        self.start_manager()
        await self.size(idle)
        self.assertEqual(self.qmemman.requests, [f"{xid}:{one << 20}", f"{xid}:{idle << 20}"])
        self.assertEqual(self.told, [])

    async def test_qmemman_leaves_out_a_small_step(self):
        """The backend stays as large as it was, and that is seen."""
        backend = self.qubesd.vms["gvp-backend"]
        backend["props"].update(memory="1308", maxmem="6692")
        backend["features"]["vm-config.gvp-sessions"] = "5"
        self.start_manager()
        await self.runs(1)
        for n in range(1, 6):
            self.window(f"disp{n}")
        await self.size(6692)
        four = self.manager.memory.wanted(4)
        self.qubesd.stop("disp5")
        await self.until(lambda: self.qmemman.requests[-1] == f"{backend['xid']}:{four << 20}")
        await asyncio.sleep(0.3)
        self.assertEqual(self.now(), 6692)
        self.qmemman.free = 0
        asked = len(self.qmemman.requests)
        self.window("disp6")                        # there is room for it already
        await asyncio.sleep(0.5)
        self.assertEqual(self.qmemman.requests[asked:], [])
        self.assertEqual(self.told, [])
        self.qubesd.stop("disp6", "disp4")          # two fewer are a larger step
        await self.size(self.manager.memory.wanted(3))

    async def test_too_little_memory(self):
        self.start_manager()
        await self.runs(1)
        await self.size(1236)
        self.qmemman.free = 1000                    # enough for a browser, not for the next one
        self.window("disp1")
        await self.size(1836)
        self.assertEqual(self.told, [])
        self.qmemman.free = 0
        self.window("disp2")
        await self.until(lambda: self.told)
        self.assertEqual(len(self.told), 1)
        await self.size(1836)
        self.qmemman.free = 3000                    # tried again without an event
        await self.size(3636)

    async def test_without_sudo(self):
        def refused(*_args):
            raise gm.subprocess.CalledProcessError(1, "sudo")
        gm.root = refused
        self.start_manager()
        await self.runs(1)
        self.window("disp1")
        await asyncio.sleep(0.3)
        self.assertEqual(self.qmemman.requests, [])

    async def test_without_qmemman(self):
        gm.QMEMMAN += ".gone"
        self.start_manager()
        await self.runs(1)
        self.window("disp1")
        await asyncio.sleep(0.3)
        self.assertEqual(self.qmemman.set, {})
        self.qubesd.stop("gvp-backend")
        await self.runs(2)

    def test_merge_guards(self):
        a, b, c, d = "ABCD"
        days = lambda: 100
        kept = gm.merge_guards({}, [a], 1000, days)
        self.assertEqual(kept, {a: [1100, 1000]})
        kept = gm.merge_guards(kept, [b, a], 1003, days)
        self.assertEqual(kept, {a: [1100, 1003], b: [1103, 1003]})
        self.assertEqual(list(kept), [a, b])                            # the first one stays the first
        kept = gm.merge_guards(kept, [c, a], 1004, days)
        # a fourth only in place of one that has not been used for a week, the last of those
        self.assertEqual(gm.merge_guards(kept, [d, a, b], 1005, days).keys(), {a, b, c})
        self.assertEqual(list(gm.merge_guards(kept, [d], 1012, days)), [a, b, d])
        # over, but still in use: remembered, and not taken for a new one
        over = gm.merge_guards(kept, [a], 1100, days)
        self.assertEqual(over[a], [1100, 1100])
        self.assertNotIn(a, gm.merge_guards(over, [b], 1101, days))
        self.assertEqual(gm.options_with("--uplink-tx-gso=on --guards=X", ["Y", "Z"]), "--uplink-tx-gso=on --guards=Y,Z")
        self.assertEqual(gm.options_with("--guards=X", []), "")

    async def test_guards(self):
        a, b, c = (x * 40 for x in "ABC")
        ready = lambda *g: f"ready guard={g[0]} circuits=3 consensus-valid-until=1 paths=100% guards={','.join(g)} clients=2"
        said, today = {}, [740000]
        self.qubesd.add("core-tor-u", klass="AppVM", state="Running", gvpool_guards="")
        self.qubesd.add("gvp-tor", klass="AppVM", gvpool_guards="")
        self.qubesd.add("other-tor", klass="AppVM", state="Running")
        for n in "12":
            self.qubesd.add(f"disp{n}", klass="DispVM", state="Running")
            self.qubesd.vms[f"disp{n}"]["props"]["template"] = "gvp-tor"
        app = qubesadmin.app.QubesLocal()
        guards = gm.Guards(app, gm.Memory(app, None).get, status=lambda q: said.get(q, ""), today=lambda: today[0])
        update = lambda: asyncio.get_running_loop().run_in_executor(None, guards.update)
        qubes = "core-tor-u", "gvp-tor", "other-tor"
        options = lambda: [self.qubesd.vms[q]["props"]["kernelopts"] for q in qubes]
        for q in qubes:
            self.qubesd.vms[q]["props"]["kernelopts"] = ""
        said.update({"core-tor-u": "NOT READY (x) " + ready(a)[6:], "other-tor": ready(a)})
        await update()
        self.assertEqual(options(), ["", "", ""])
        said.update({"core-tor-u": ready(a), "disp1": ready(b), "disp2": ready(b, c)})
        await update()
        self.assertEqual(options(), [f"--guards={a}", f"--guards={b},{c}", ""])
        self.assertRegex(self.qubesd.vms["gvp-tor"]["features"]["gvpool-guards"], rf"^{b}:740\d\d\d:740000 {c}:740\d\d\d:740000$")
        done = len(self.calls)
        await update()
        self.assertFalse([m for m, *_ in self.calls[done:] if m.endswith(".Set")])
        # a guard for four months at most, though the tor qube runs on
        today[0] += 121
        await update()
        self.assertEqual(options()[0], "")
        # one that the user names is the only one
        self.qubesd.vms["core-tor-u"]["props"]["kernelopts"] = f"--guard={c}"
        said["core-tor-u"] = ready(b)
        await update()
        self.assertEqual(options()[0], f"--guard={c}")
        # nothing but the exact form is taken from the tor qube
        for text in ready(a).replace("guards=", "guards=--x,"), ready(a.lower()), "ready guards=" + a, "":
            self.assertIsNone(gm.Guards.ANSWER.match(text), text)

    def test_age(self):
        self.assertEqual(gm.verdict(1000, 1000), (True, None))
        self.assertEqual(gm.verdict(1034, 1000), (True, None))
        self.assertEqual(gm.verdict(1035, 1000), (True, 35))
        self.assertEqual(gm.verdict(1070, 1000), (False, 0))
        # an urgent one is waiting since day 1010
        self.assertEqual(gm.verdict(1010, 1000, 1010), (True, 3))
        self.assertEqual(gm.verdict(1013, 1000, 1010), (False, 0))
        self.assertEqual(gm.verdict(1013, 1000, 1010, 1020), (True, 7))
        self.assertEqual(gm.verdict(1100, 1000, None, 1100), (False, 0))

    async def test_an_old_release_is_not_started(self):
        features = self.qubesd.vms["gvp-backend"]["features"]
        features["gvpool-release"] = "2026010112 16.0.4 2026-01-01"
        today, newer = [datetime.date(2026, 1, 20).toordinal()], [""]
        app = qubesadmin.app.QubesLocal()
        said = []
        windows = [1]
        age = gm.Age(app.domains["gvp-backend"], lambda: windows[0], tell=said.append, newer=lambda: newer[0], today=lambda: today[0])
        update = lambda: asyncio.get_running_loop().run_in_executor(None, age.update)
        self.assertTrue(await update())
        self.assertEqual(said, [])
        newer[0] = "2026012012 16.0.5 0\n"
        self.assertTrue(await update())
        self.assertTrue(await update())
        self.assertEqual(len(said), 1)                      # once a day
        self.assertIn("16.0.5 is ready", said[0])
        today[0], newer[0] = datetime.date(2026, 2, 10).toordinal(), ""
        self.assertTrue(await update())
        self.assertIn("40 days old", said[1])
        self.assertNotIn("prohibit-start", features)
        newer[0] = "2026021012 16.0.6 1\n"
        self.assertTrue(await update())
        self.assertEqual(features["gvpool-urgent"], "2026-02-10")
        today[0] += 3
        self.assertFalse(await update())
        self.assertIn("too old", features["prohibit-start"])
        self.assertIn("does not start any more", said[2])
        # a browser that is open stays; the one that waits does not come back
        self.start_manager()
        self.manager.age.newer, self.manager.age.today, self.manager.age.tell = age.newer, age.today, said.append
        await self.until(lambda: "admin.vm.List" in [m for m, *_ in self.calls])
        await asyncio.sleep(0.5)
        self.assertEqual((self.state(), self.starts()), ("Halted", []))
        await self.stop_manager()
        features["gvpool-anyway"] = "2026-02-20"
        self.start_manager()
        self.manager.age.newer, self.manager.age.today, self.manager.age.tell = age.newer, age.today, said.append
        await self.runs(1)
        self.assertNotIn("prohibit-start", features)
        # it runs without a window when its time is over
        await self.stop_manager()
        today[0] += 30
        self.start_manager()
        self.manager.age.newer, self.manager.age.today, self.manager.age.tell = age.newer, age.today, said.append
        await self.until(lambda: self.state() == "Halted")
        await asyncio.sleep(0.5)
        self.assertEqual(self.starts(), ["gvp-backend"])

    def test_screen_size(self):
        self.assertEqual(gm.screen_size(["1920 1080 0 0 1 1", "1080 1920 1920 0 1 1"]), (3000, 1920))
        self.assertIsNone(gm.screen_size([]))


if __name__ == "__main__":
    unittest.main()
