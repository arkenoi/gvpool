#!/usr/bin/env python3
"""Tests dom0/install.sh and uninstall.sh with the real qvm-* tools against a
simulated qubesd (fake_qubesd.py), and the policy with the real parser.

PYTHONPATH must lead to qubesadmin (qubes-core-admin-client), xcffib, Xlib
and qrexec (qubes-core-qrexec).
"""
import copy
import hashlib
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

from fake_qubesd import Qubesd

DOM0 = pathlib.Path(__file__).resolve().parent.parent / "dom0"
TOOLS = "qvm-check qvm-create qvm-features qvm-kill qvm-ls qvm-prefs qvm-remove qvm-start qvm-tags qubes-prefs".split()
ARGS = ["--template", "gvp-template", "--tor", "sys-whonix"]


class InstallTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        t = pathlib.Path(self.tmp.name)
        self.calls = []
        self.q = Qubesd(str(t / "qubesd.sock"), self.calls)
        self.q.add("gvp-template", klass="TemplateVM")
        self.q.add("sys-whonix", klass="AppVM", state="Running")
        self.q.kernels = lambda: ["6.12.47-1.fc41", *(p.name for p in t.glob("root/var/lib/qubes/vm-kernels/*") if (p / "vmlinuz").exists())]
        self.q.serve()
        self.q.default_netvm = ""
        self.bundle = t / "bundle"
        shutil.copytree(DOM0, self.bundle)
        (self.bundle / "vm-kernels/gvp-proxy").mkdir(parents=True)
        (self.bundle / "vm-kernels/gvp-proxy/vmlinuz").write_bytes(b"kernel")
        (self.bundle / "vm-kernels/gvp-tor").mkdir()
        (self.bundle / "vm-kernels/gvp-tor/vmlinuz").write_bytes(b"tor kernel")
        subprocess.run("find . -type f ! -name SHA256SUMS | xargs sha256sum > SHA256SUMS", shell=True, cwd=self.bundle, check=True)
        (t / "bin").mkdir()
        for tool in TOOLS:
            self.program(tool, f"#!{sys.executable}\n"
                         f"import qubesadmin.app, qubesadmin.config\nqubesadmin.config.QUBESD_SOCKET = {str(t / 'qubesd.sock')!r}\n"
                         f"qubesadmin.Qubes = qubesadmin.app.QubesLocal\n"
                         f"import sys\nfrom qubesadmin.tools import {tool.replace('-', '_')} as tool\nsys.exit(tool.main())\n")
        self.program("sudo", '#!/bin/sh\n[ "$1" != -kn ] || shift\nexec "$@"\n')
        self.versions()
        self.program("pkill", f'#!/bin/sh\necho "$*" >> {t}/pkill\n')
        self.program("xrandr", "#!/bin/sh\necho 'Screen 0: minimum 320 x 200, current 1920 x 1080, maximum 16384 x 16384'\n")
        # what they do is up to Qubes; here only that they are called
        self.home = t / "home"
        menu = self.home / ".local/share/qubes-appmenus/gvp-template/apps.templates"
        icons = menu.parent / "apps.tempicons"
        self.program("qvm-sync-appmenus", f"#!/bin/sh\nqvm-check --quiet --running $1 || {{ echo not running >&2; exit 2; }}\necho sync $1 >> {t}/menu\nmkdir -p {menu} {icons}\ntouch {menu}/tor-browser.desktop {menu}/tor-browser-safer.desktop {icons}/tor-browser.png\n")
        self.program("qvm-appmenus", f"#!/bin/sh\necho $* >> {t}/menu\n")
        self.program("qvm-shutdown", "#!/bin/sh\n")
        self.root = t / "root"
        self.env = {**os.environ, "HOME": str(self.home), "PATH": f"{t}/bin:{os.environ['PATH']}", "GVP_DESTDIR": str(self.root)}

    def tearDown(self):
        self.q.stop_serving()
        self.tmp.cleanup()

    def program(self, name, text):
        p = pathlib.Path(self.tmp.name, "bin", name)
        p.write_text(text, encoding="utf-8")
        p.chmod(0o755)

    def versions(self, xen="4.19.6-10.fc41", gui="4.3.21", kernel="6.18.53-1.fc41", installed=1000):
        self.program("rpm", f"#!/bin/sh\ncase $* in *xen-hypervisor) [ -n '{xen}' ] && echo {xen} {installed} ;; *qubes-gui-daemon) echo {gui} ;; *) exit 1 ;; esac\n")
        self.q.defaults["kernel"] = ("str", kernel)

    def script(self, name, *args, fails=False, answer="", talks=False):
        r = subprocess.run([self.bundle / name, *args], env=self.env, input=answer, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode != 0, fails, r.stdout + r.stderr)
        if not talks:
            self.assertEqual(fails, bool(r.stderr), r.stderr)
        return r.stdout + r.stderr

    def changes(self):
        read = ("Get", "GetAll", "List", "CurrentState", "Index", "CheckWithTemplate")
        return [c for c in self.calls if c[0].rpartition(".")[2] not in read]

    def value(self, vm, prop):
        default, _, value = self.q.property(vm, prop)
        self.assertFalse(default, f"{vm} {prop} is only a default")
        return str(value)

    def files(self):
        return sorted(str(p.relative_to(self.root)) for p in self.root.rglob("*") if p.is_file())

    def settings(self, vm, *names):
        return [self.value(vm, n) for n in names]

    def policy(self):
        return (self.root / "etc/qubes/policy.d/30-gvpool.policy").read_text()

    def test_install_repeat_shrink_remove(self):
        before = copy.deepcopy(self.q.vms)
        self.script("install.sh", *ARGS)
        self.assertEqual(set(self.q.vms) - set(before), {"gvp-dvm", "gvp-backend", "fata-morgana"})
        for vm in ("gvp-dvm", "gvp-backend", "fata-morgana"):
            self.assertIn(self.value(vm, "netvm"), ("", "None"))
            self.assertIn(self.value(vm, "audiovm"), ("", "None"))
        self.assertEqual(self.value("gvp-dvm", "template_for_dispvms"), "True")
        self.assertEqual(self.q.vms["gvp-dvm"]["features"]["internal"], "1")
        backend = self.q.vms["gvp-backend"]
        self.assertEqual((backend["class"], backend["props"]["template"]), ("DispVM", "gvp-dvm"))
        self.assertEqual(self.settings("gvp-backend", "memory", "maxmem"), ["1236", "4220"])
        self.assertEqual(backend["features"], {
            "gvpool-managed": "1", "gui": "", "internal": "1", "vm-config.gvp-screen": "1920x1080", "vm-config.gvp-pool": "1",
            "vm-config.gvp-session-mib": "1200", "vm-config.gvp-sessions": "3", "vm-config.gvp-waiting-mib": "600", "vm-config.gvp-tor-control": "0",
            "gvpool-options": " ".join(ARGS)})

        # the one qube that is in the menu
        self.assertEqual(self.settings("fata-morgana", "template", "template_for_dispvms", "kernel", "kernelopts", "virt_mode", "memory", "maxmem", "vcpus"),
                         ["gvp-template", "True", "gvp-proxy", "", "pvh", "64", "0", "1"])
        gui = self.q.vms["fata-morgana"]
        self.assertEqual((gui["class"], gui["tags"]), ("AppVM", ["gvp-proxy"]))
        self.assertEqual({k: gui["features"].get(k) for k in ("gui", "internal", "appmenus-dispvm", "menu-items", "preload-dispvm-max")},
                         {"gui": "1", "internal": None, "appmenus-dispvm": "1", "menu-items": "tor-browser.desktop tor-browser-safer.desktop", "preload-dispvm-max": "1"})
        for f in "qrexec", "supported-rpc.qubes.WaitForRunningSystem":      # or qubesd refuses the preload
            self.assertEqual(gui["features"][f], "1")
        menu = pathlib.Path(self.tmp.name, "menu")
        self.assertEqual(menu.read_text(), "sync gvp-template\n--update --force fata-morgana\n")
        files = self.files()
        self.assertEqual(len(files), 6, files)
        self.assertIn("etc/qubes/policy.d/31-gvpool.policy", files)
        self.assertEqual(self.policy().count("allow target=sys-whonix"), 2)
        self.assertIn("allow target=sys-whonix autostart=no", self.policy())
        self.assertTrue((self.root / "usr/local/bin/gvpool-manager").stat().st_mode & stat.S_IXUSR)

        # the same again only throws away the proxies made in advance
        self.calls.clear()
        self.script("install.sh", *ARGS)
        self.assertEqual({(m, a) for m, a, _ in self.changes()},
                         {("admin.vm.feature.Remove", "preload-dispvm-max"), ("admin.vm.feature.Set", "preload-dispvm-max")})
        self.assertEqual(menu.read_text().count("sync"), 1)

        # over an installation of a version that had the questions in the first file
        late = self.root / "etc/qubes/policy.d/31-gvpool.policy"
        first = self.policy()
        self.assertNotIn(" ask", "".join(line for line in first.splitlines(True) if not line.startswith("#")))
        (self.root / "etc/qubes/policy.d/30-gvpool.policy").write_text(
            first + "qubes.ClipboardPaste * @tag:gvp-proxy @anyvm ask\nqubes.Filecopy * @tag:gvp-proxy @anyvm ask\n")
        late.unlink()
        self.script("install.sh", *ARGS)
        self.assertEqual(self.policy(), first)
        self.assertEqual(late.read_text(), (DOM0 / "31-gvpool.policy").read_text())

        # a tor qube with a control port, and back
        for args, want in ([*ARGS, "--tor-control"], "1"), (ARGS, "0"):
            self.script("install.sh", *args)
            self.assertEqual(self.q.vms["gvp-backend"]["features"]["vm-config.gvp-tor-control"], want)
        self.calls.clear()

        # smaller, with everything running; it asks first
        self.q.run(self.q.start("gvp-backend"))
        self.q.add("disp1", klass="DispVM", gvpool_managed="1")
        self.q.vms["disp1"]["props"]["template"] = "fata-morgana"
        self.q.add("disp2", klass="DispVM")
        self.q.vms["disp2"]["props"]["template"] = "gvp-template"
        self.q.run(self.q.start("disp1"))
        self.q.run(self.q.start("disp2"))
        self.script("install.sh", *ARGS, "--sessions", "2", answer="n\n", fails=True)
        self.assertEqual(self.changes(), [])
        self.script("install.sh", *ARGS, "--sessions", "2", "--yes")
        self.assertNotIn("disp1", self.q.vms)
        self.assertEqual(self.q.vms.pop("disp2")["state"], "Running")   # somebody else's
        self.assertEqual(self.q.vms["gvp-backend"]["state"], "Halted")
        self.assertEqual(self.settings("gvp-backend", "memory", "maxmem"), ["1200", "2984"])
        self.program("sudo", '#!/bin/sh\n[ "$1" != -kn ] && exec "$@"\n')     # wants a password
        self.script("install.sh", *ARGS, "--sessions", "2", "--yes")
        self.assertEqual(self.settings("gvp-backend", "memory", "maxmem"), ["2984", "0"])

        self.script("uninstall.sh")
        self.assertEqual({n: v["class"] for n, v in self.q.vms.items()}, {n: v["class"] for n, v in before.items()})
        self.assertEqual(self.files(), [])

    def test_says_what_is_too_old(self):
        fine = self.script("install.sh", *ARGS)
        self.assertNotIn("NOT SAFE", fine)
        for versions, words in [
            ({"xen": "4.19.6-9.fc41"}, "Xen is 4.19.6-9.fc41"), ({"installed": 9999999999}, "the old one still runs"),
            ({"xen": ""}, "the version of Xen could not be read"),
            ({"gui": "4.3.9"}, "qubes-gui-daemon is 4.3.9"), ({"kernel": "6.12.47-1.fc41"}, "the kernel of gvp-backend is 6.12.47-1.fc41"),
            ({"kernel": ""}, "not from dom0"),
        ]:
            self.versions(**versions)
            said = self.script("install.sh", *ARGS).partition("NOT SAFE YET")[2]
            self.assertIn(words, said)
            self.assertEqual(said.count("  * "), 1, said)
        self.versions("4.20.1-1.fc42", "4.10.0", "6.18.100-1.fc41")
        self.assertNotIn("NOT SAFE", self.script("install.sh", *ARGS))

    def test_one_tor_for_all(self):
        before = set(self.q.vms)
        self.q.add("fw-net", klass="AppVM", state="Running")
        self.q.default_netvm = "fw-net"
        first = ["--template", "gvp-template"]
        self.script("install.sh", *first)
        want = ["True", "True", "gvp-tor", "", "fw-net", "96", "0"]
        names = "autostart", "provides_network", "kernel", "kernelopts", "netvm", "memory", "maxmem"
        self.assertEqual(self.settings("core-tor-u", *names), want)
        self.assertEqual(self.q.vms["core-tor-u"]["tags"], ["gvp-tor"])
        self.assertEqual(self.q.vms["gvp-backend"]["features"]["vm-config.gvp-tor-control"], "1")
        self.assertEqual(self.policy().count("allow target=core-tor-u"), 2)
        self.assertIn("allow target=core-tor-u autostart=no\n", self.policy())
        # an option that was forgotten does not lead to another tor
        self.calls.clear()
        self.assertIn("say again which tor", self.script("install.sh", *first, fails=True))
        self.assertEqual(self.changes(), [])
        # to a tor for each browser and back, with one of them running
        self.script("install.sh", *first, "--own-tor", "fw-net")
        self.assertNotIn("core-tor-u", self.q.vms)
        self.q.add("disp1", klass="DispVM", gvpool_managed="1")
        self.q.vms["disp1"]["props"]["template"] = "gvp-tor"
        self.q.run(self.q.start("disp1"))
        shared = [*first, "--shared-tor", "fw-net", "--yes"]
        self.script("install.sh", *shared)
        self.assertNotIn("gvp-tor", self.q.vms)
        self.assertEqual(self.settings("core-tor-u", *names), want)
        # a new kernel needs a stopped qube, but not at the cost of other qubes
        self.q.run(self.q.start("core-tor-u"))
        self.script("install.sh", *shared)
        self.assertEqual(self.q.vms["core-tor-u"]["state"], "Halted")
        self.q.add("mine", klass="AppVM")
        self.q.vms["mine"]["props"]["netvm"] = "core-tor-u"
        self.q.run(self.q.start("core-tor-u"))
        self.assertIn("restart it yourself", self.script("install.sh", *shared))
        self.script("uninstall.sh")
        self.assertEqual(self.q.vms["core-tor-u"]["state"], "Running")
        self.assertEqual(self.files(), ["var/lib/qubes/vm-kernels/gvp-tor/vmlinuz"])
        del self.q.vms["mine"]
        self.script("uninstall.sh")
        self.assertEqual(set(self.q.vms), before | {"fw-net"})
        self.assertEqual(self.files(), [])

    def test_a_tor_qube_that_was_there(self):
        self.q.add("core-tor-u", state="Running")
        was = copy.deepcopy(self.q.vms["core-tor-u"])
        self.script("install.sh", "--template", "gvp-template")     # and no netvm is needed
        self.assertEqual(self.policy().count("allow target=core-tor-u"), 2)
        self.assertEqual(self.q.vms["gvp-backend"]["features"]["vm-config.gvp-tor-control"], "1")
        self.assertEqual(self.q.vms["core-tor-u"], was)
        self.script("install.sh", *ARGS, "--keep-guards", fails=True)
        # only when it is asked for
        self.script("install.sh", "--template", "gvp-template", "--shared-tor", "sys-whonix", "--keep-guards")
        self.assertEqual(self.q.vms["core-tor-u"]["features"].get("gvpool-guards"), "")
        self.script("install.sh", *ARGS)
        self.script("uninstall.sh")
        self.assertEqual(self.q.vms["core-tor-u"], was)
        self.assertEqual(self.files(), [])

    def test_a_tor_for_each_browser(self):
        before = set(self.q.vms)
        self.q.add("fw-net", klass="AppVM", state="Running")
        guard = "0123456789ABCDEF" * 2 + "01234567"
        own = ["--template", "gvp-template", "--own-tor", "fw-net"]
        self.script("install.sh", *own)
        self.assertEqual(self.settings("gvp-tor", "template_for_dispvms", "kernel", "kernelopts", "netvm", "memory", "maxmem"),
                         ["True", "gvp-tor", "", "fw-net", "96", "0"])
        self.assertEqual(self.q.vms["gvp-tor"]["tags"], ["gvp-tor"])
        self.assertEqual(self.q.vms["gvp-tor"]["features"]["internal"], "1")
        self.assertEqual(self.q.vms["gvp-backend"]["features"]["vm-config.gvp-tor-control"], "1")
        self.assertEqual(self.policy().count("allow target=@dispvm:gvp-tor\n"), 2)     # none with autostart=no
        self.assertNotIn("@TORVM@", self.policy())
        # what gvpool-manager has written down stays
        self.assertEqual(self.q.vms["gvp-tor"]["features"]["gvpool-guards"], "")
        self.q.vms["gvp-tor"]["props"]["kernelopts"] = "--guards=" + guard
        self.q.vms["gvp-tor"]["features"]["gvpool-guards"] = guard + ":740000:740000"
        self.script("install.sh", *own)
        self.assertEqual(self.value("gvp-tor", "kernelopts"), "--guards=" + guard)
        self.assertEqual(self.q.vms["gvp-tor"]["features"]["gvpool-guards"], guard + ":740000:740000")
        self.script("install.sh", *own, "--tor-guard", guard)
        self.assertEqual(self.value("gvp-tor", "kernelopts"), "--guard=" + guard)
        self.assertNotIn("gvpool-guards", self.q.vms["gvp-tor"]["features"])
        self.assertIn("--keep-guards is for", self.script("install.sh", *own, "--keep-guards", fails=True))
        # from one to the other
        self.script("install.sh", *ARGS)
        self.assertNotIn("gvp-tor", self.q.vms)
        self.script("install.sh", *own)
        self.script("uninstall.sh")
        self.assertEqual(set(self.q.vms), before | {"fw-net"})
        self.assertEqual(self.files(), [])

    def test_small_kernel(self):
        kernels = self.root / "var/lib/qubes/vm-kernels/gvp-backend"
        self.assertIn("without a kernel", self.script("install.sh", *ARGS, "--small-kernel", fails=True))
        own = self.bundle / "vm-kernels/gvp-backend"
        own.mkdir()
        for name, text in ("vmlinuz", "small"), ("version", "6.18.71\n"), ("default-kernelopts-common.txt", "a b \n"), ("default-kernelopts-nopci.txt", "\n"):
            (own / name).write_text(text)
        subprocess.run("find . -type f ! -name SHA256SUMS | xargs sha256sum > SHA256SUMS", shell=True, cwd=self.bundle, check=True)
        self.assertNotIn("NOT SAFE", self.script("install.sh", *ARGS, "--small-kernel"))
        self.assertEqual(self.value("gvp-backend", "kernel"), "gvp-backend")
        self.assertEqual((kernels / "default-kernelopts-common.txt").read_text(), "a b \n")
        (own / "version").write_text("6.18.1\n")
        subprocess.run("find . -type f ! -name SHA256SUMS | xargs sha256sum > SHA256SUMS", shell=True, cwd=self.bundle, check=True)
        self.assertIn("the kernel of gvp-backend is 6.18.1", self.script("install.sh", *ARGS, "--small-kernel"))
        self.script("install.sh", *ARGS)
        self.assertTrue(self.q.property("gvp-backend", "kernel")[0])        # Qubes' default again
        self.script("uninstall.sh")
        self.assertEqual(self.files(), [])

    def release(self, number, browser="16.0.5", urgent=0, sign=None):
        """puts a release into the directory `dist` of the build qube"""
        t = pathlib.Path(self.tmp.name)
        dist, new = t / "dist", t / "new"
        shutil.rmtree(new, ignore_errors=True)
        dist.mkdir(exist_ok=True)
        text = f"fata-morgana 1\nnumber {number}\nbrowser {browser}\nbuilt 2026-12-30\nurgent {urgent}\n"
        shutil.copytree(self.bundle, new / "gvpool-dom0")
        (new / "gvpool-dom0/RELEASE").write_text(text)
        subprocess.run("find . -type f ! -name SHA256SUMS | xargs sha256sum > SHA256SUMS", shell=True, cwd=new / "gvpool-dom0", check=True)
        (new / "gvpool-backend").mkdir()
        (new / "gvpool-backend/install.sh").write_text(f"echo {number} >> {t}/template\n")
        for part in "dom0", "backend":
            f = dist / f"gvpool-{part}.tar.gz"
            subprocess.run(["tar", "-C", new, "-czf", f, f"gvpool-{part}"], check=True)
            text += f"{part} {hashlib.sha256(f.read_bytes()).hexdigest()} {f.stat().st_size}\n"
        (dist / "release.txt").write_text(text)
        if sign:
            subprocess.run(["openssl", "pkeyutl", "-sign", "-rawin", "-inkey", sign, "-in", dist / "release.txt", "-out", dist / "release.txt.sig"], check=True)
        return dist

    def test_update(self):
        t = pathlib.Path(self.tmp.name)
        self.q.add("builder", klass="AppVM", state="Running")
        self.program("qvm-run", f"#!/bin/sh\necho \"$*\" >> {t}/runs\nfor c; do :; done\nexec sh -c \"$c\"\n")
        self.program("systemd-cat", f"#!/bin/sh\necho \"$*\" >> {t}/started\n")
        self.script("install.sh", *ARGS, "--sessions", "2")
        features = self.q.vms["gvp-backend"]["features"]
        update = self.root / "usr/local/bin/gvpool-update"
        self.assertIn("--from", self.script(update, fails=True))
        self.assertEqual(self.script(update, "--check"), "")
        dist = self.release("2026123012")
        self.script(update, "--from", "nobody", dist, fails=True)
        self.script(update, "--from", "builder", f"{dist};x", fails=True)
        self.script(update, "--from", "builder", dist)
        self.assertEqual(features["gvpool-from"], f"builder {dist}")
        self.assertEqual(self.script(update, "--check"), "2026123012 16.0.5 0\n")
        self.assertIn("--no-autostart", (t / "runs").read_text().splitlines()[-1])
        self.assertIn("nothing changed", self.script(update, answer="n\n", fails=True, talks=True))
        self.assertFalse((t / "template").exists())
        features["prohibit-start"] = "old"
        self.assertIn("release 2026123012", self.script(update, answer="y\n", talks=True))
        self.assertEqual((t / "template").read_text(), "2026123012\n")
        self.assertEqual(features["gvpool-release"], "2026123012 16.0.5 2026-12-30")
        self.assertNotIn("prohibit-start", features)
        self.assertEqual(features["vm-config.gvp-sessions"], "2")       # as it was installed
        self.assertIn("gvpool-manager", (t / "started").read_text())
        self.assertIn("nothing newer", self.script(update))

        # neither an older one, nor one that is damaged or of another form
        self.release("2026123011")
        self.assertIn("nothing newer", self.script(update))
        self.script(t / "new/gvpool-dom0/install.sh", *ARGS, fails=True)
        self.release("2026123109")
        good = (dist / "release.txt").read_text()
        (dist / "gvpool-backend.tar.gz").write_bytes(b"x" * (dist / "gvpool-backend.tar.gz").stat().st_size)
        self.script(update, answer="y\n", fails=True, talks=True)
        (dist / "gvpool-dom0.tar.gz").write_bytes(b"x")
        self.assertIn("damaged", self.script(update, answer="y\n", fails=True, talks=True))
        for bad in good + "more\n", good.replace("16.0.5", "16.0.5 $(x)"), good.replace("fata-morgana 1", "fata-morgana 2"), "x" * 5000, "":
            (dist / "release.txt").write_text(bad)
            self.assertIn("cannot read", self.script(update, fails=True))
            self.assertEqual(self.script(update, "--check"), "")
        self.assertEqual((t / "template").read_text(), "2026123012\n")
        self.assertEqual(features["gvpool-release"], "2026123012 16.0.5 2026-12-30")

        # with a key, only what it has signed
        for k in "mine", "other":
            subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", t / k], check=True)
        subprocess.run(["openssl", "pkey", "-in", t / "mine", "-pubout", "-out", t / "mine.pub"], check=True)
        self.script(update, "--from", "builder", dist, "--key", dist / "release.txt", fails=True)
        self.script(update, "--from", "builder", dist, "--key", t / "mine.pub")
        self.release("2026123110", urgent=1)
        self.assertIn("no good signature", self.script(update, fails=True))
        self.release("2026123110", urgent=1, sign=t / "other")
        self.assertIn("no good signature", self.script(update, "--check", fails=True))
        self.release("2026123110", urgent=1, sign=t / "mine")
        self.assertEqual(self.script(update, "--check"), "2026123110 16.0.5 1\n")
        self.script(update, answer="y\n", talks=True)
        self.assertEqual(features["gvpool-release"], "2026123110 16.0.5 2026-12-30")

        features["prohibit-start"] = "old"
        self.script(update, "--anyway", "7")
        self.assertNotIn("prohibit-start", features)
        self.assertRegex(features["gvpool-anyway"], r"^20\d\d-\d\d-\d\d$")

    def test_replaces_the_first_version(self):
        self.q.add("gvp-proxy-1", state="Running", gvpool_managed="1")
        self.q.add("gvp-proxy-2")       # not ours
        old = self.root / "usr/local/bin/gvpool-launch"
        old.parent.mkdir(parents=True)
        old.write_text("# gvpool-managed-file\n")
        self.script("install.sh", *ARGS)
        self.assertNotIn("gvp-proxy-1", self.q.vms)
        self.assertIn("gvp-proxy-2", self.q.vms)
        self.assertFalse(old.exists())

    def test_refuses_what_it_did_not_make(self):
        self.q.add("fata-morgana", klass="AppVM", state="Running")
        self.q.add("gvp-backend", klass="AppVM", state="Running")
        self.assertIn("not made by this script", self.script("install.sh", *ARGS, fails=True))
        self.script("uninstall.sh")
        self.assertEqual(self.changes(), [])
        del self.q.vms["fata-morgana"], self.q.vms["gvp-backend"]
        policy = self.root / "etc/qubes/policy.d/30-gvpool.policy"
        policy.parent.mkdir(parents=True)
        policy.write_text("mine")
        self.assertIn("not made by this script", self.script("install.sh", *ARGS, fails=True))
        self.assertEqual((self.changes(), policy.read_text()), ([], "mine"))
        self.script("uninstall.sh")
        self.assertEqual((self.changes(), policy.read_text()), ([], "mine"))

    def test_bad_arguments(self):
        for args in ([], ["--template", "nope", "--tor", "sys-whonix"], [*ARGS, "--sessions", "0"], [*ARGS, "--waiting", "9"],
                     ["--template", "sys-whonix", "--tor", "sys-whonix"], [*ARGS, "--sessions"],
                     [*ARGS, "--own-tor", "sys-whonix"], [*ARGS, "--shared-tor", "sys-whonix"], ["--template", "gvp-template", "--tor", ""], [*ARGS, "--tor-guard", "0" * 40], ["--template", "gvp-template"],
                     ["--template", "gvp-template", "--own-tor", "sys-whonix", "--tor-guard", "x"]):
            self.script("install.sh", *args, fails=True)
        (self.bundle / "gvpool-manager").write_text("changed")
        self.script("install.sh", *ARGS, fails=True)
        self.assertEqual(self.changes(), [])


@unittest.skipIf(os.getuid(), "needs root")
class BackendTest(unittest.TestCase):
    def test_install_update_remove(self):
        with tempfile.TemporaryDirectory() as tmp:
            t = pathlib.Path(tmp)
            backend = DOM0.parent / "backend"
            bundle, dest = t / "bundle", t / "dest"
            (bundle / "lib").mkdir(parents=True)
            (bundle / "lib/root.erofs").touch()
            shutil.copy(backend / "install.sh", bundle)
            shutil.copy(backend / "qubes/gvpool.service", bundle)
            shutil.copy(backend / "qubes/gvpool-clock.timer", bundle)
            for name in "tor-browser.desktop", "tor-browser-safer.desktop":
                shutil.copy(backend / "qubes" / name, bundle)
            shutil.copy(backend / "qubes/fata-morgana.svg", bundle)
            shutil.copytree(backend / "qubes/rpc-config", bundle / "rpc-config")
            shutil.copy(backend / "qubes/gvpool-start", bundle / "lib")

            def run(*args, code=0):
                r = subprocess.run(["sh", bundle / "install.sh", *args], env={**os.environ, "DESTDIR": str(dest)}, capture_output=True, text=True)
                self.assertEqual(r.returncode, code, r.stderr)

            (dest / "usr/bin").mkdir(parents=True)
            run(code=1)                                 # no qrexec agent
            (dest / "usr/bin/qrexec-client-vm").touch(0o755)
            run(code=1)                                 # no group qubes
            (dest / "etc").mkdir()
            (dest / "etc/group").write_text("root:x:0:\nqubes:x:98:user\n")
            (dest / "usr/lib/gvpool/root").mkdir(parents=True)  # from an earlier version
            run()
            self.assertFalse((dest / "usr/lib/gvpool/root").exists())
            self.assertTrue((dest / "usr/lib/gvpool/root.erofs").exists())
            self.assertTrue(os.access(dest / "usr/lib/gvpool/gvpool-start", os.X_OK))
            self.assertEqual(os.readlink(dest / "etc/qubes-rpc/gvp.Display"), "/run/gvpool/display.sock")
            self.assertEqual((dest / "etc/systemd/system/multi-user.target.wants/gvpool.service").read_text(),
                             (backend / "qubes/gvpool.service").read_text())
            self.assertIn("gvpool-clock.timer", (dest / "etc/systemd/system/gvpool.service").read_text())
            self.assertTrue((dest / "etc/systemd/system/gvpool-clock.timer").exists())
            run("--remove")
            self.assertEqual([p.name for p in dest.rglob("*") if not p.is_dir()], ["group", "qrexec-client-vm"])


class PolicyTest(unittest.TestCase):
    def test_policy(self):
        from qrexec.policy.parser import Request, StringPolicy
        from qrexec import exc
        early = (DOM0 / "30-gvpool.policy.in").read_text().replace("@TORVM@", "sys-whonix").replace("@AGAIN@", " autostart=no")
        late = (DOM0 / "31-gvpool.policy").read_text()
        stock = "\n* * @anyvm @anyvm allow\n* * @anyvm @adminvm allow\n"
        # as dom0 reads them: ours, what sorts between the two (the user's 30-user.policy, qtb's 30-qtb.policy), ours
        # again, Qubes Global Config's 50-config-..., Qubes' own
        def read(users="", config=""):
            return StringPolicy(policy={"__main__": early + "\n" + users + "\n" + late + "\n" + config + stock})
        policy = read()
        def vm(kind, tags=()):
            return {"tags": list(tags), "type": kind, "default_dispvm": None, "dispvm_allowed": False, "template_for_dispvms": False,
                    "power_state": "Running", "icon": "x", "guivm": "dom0", "uuid": "0", "internal": False, "is_preload": False, "relayvm": None}
        info = {"domains": {
            "dom0": vm("AdminVM"), "sys-whonix": vm("AppVM"), "work": vm("AppVM"), "gvp-backend": vm("DispVM"),
            "gvp-proxy-1": vm("StandaloneVM", ["gvp-proxy"]), "gvp-proxy-2": vm("StandaloneVM", ["gvp-proxy"])}}

        def ask(source, service, target, arg="+"):
            try:
                r = policy.evaluate(Request(service, arg, source, target, system_info=info))
            except exc.AccessDenied:
                return "deny"
            return getattr(r, "target", None) and type(r).__name__ == "AllowResolution" and str(r.target) or type(r).__name__

        self.assertEqual(ask("gvp-proxy-1", "gvp.Display", "@default"), "gvp-backend")
        self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "@default"), "sys-whonix")
        self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "@default", "+again"), "sys-whonix")
        self.assertEqual(ask("gvp-proxy-1", "qtb.SocksMux", "@default", "+again"), "deny")
        self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "work", "+again"), "deny")
        # only a browser that has just been given out starts the tor qube
        info["domains"]["sys-whonix"]["power_state"] = "Halted"
        self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "@default"), "sys-whonix")
        with self.assertRaises(exc.AccessDenied) as denied:
            policy.evaluate(Request("qtb.SocksMux", "+again", "gvp-backend", "@default", system_info=info))
        self.assertFalse(denied.exception.notify)       # no pop-up every few seconds
        info["domains"]["sys-whonix"]["power_state"] = "Running"
        # the agent's qubes-sync-time.service; a proxy has no clock to set
        self.assertEqual(ask("gvp-backend", "qubes.GetDate", "@default", "+nanoseconds"), "dom0")
        self.assertEqual(ask("gvp-backend", "qubes.GetDate", "work", "+nanoseconds"), "deny")
        self.assertEqual(ask("gvp-proxy-1", "qubes.GetDate", "@default", "+nanoseconds"), "deny")
        self.assertEqual(ask("gvp-proxy-1", "qubes.ClipboardPaste", "work"), "AskResolution")
        for source in ("gvp-proxy-1", "gvp-backend"):
            for target in ("@default", "work", "dom0", "@adminvm", "sys-whonix", "gvp-proxy-2", "gvp-backend"):
                for service in ("qubes.VMShell", "qubes.Filecopy", "admin.vm.List", "qubes.OpenURL", "gvp.Display", "qtb.SocksMux"):
                    if source == target or (target == "@default" and service in ("gvp.Display", "qtb.SocksMux")):
                        continue
                    asks = (source, service) == ("gvp-proxy-1", "qubes.Filecopy") and target in ("@default", "work", "sys-whonix")
                    self.assertEqual(ask(source, service, target), "AskResolution" if asks else "deny", (source, service, target))
        self.assertEqual(ask("gvp-proxy-1", "qtb.SocksMux", "@default"), "deny")
        self.assertEqual(ask("gvp-backend", "gvp.Display", "@default"), "deny")
        self.assertEqual(ask("work", "gvp.Display", "gvp-backend"), "deny")
        self.assertEqual(ask("work", "gvp.Display", "@default"), "deny")

        # A disposable of its own (@dispvm) is never a proxy's to have, and without a line of the user's no new
        # disposable of Fata Morgana's template is.
        info["domains"]["fata-morgana"] = {**vm("AppVM", ["gvp-proxy"]), "template_for_dispvms": True, "power_state": "Halted"}
        info["domains"]["work-dvm"] = {**vm("AppVM"), "template_for_dispvms": True}
        for service in "qubes.Filecopy", "qubes.OpenURL", "qubes.VMShell":
            self.assertEqual(ask("gvp-proxy-1", service, "@dispvm"), "deny", service)
            self.assertEqual(ask("gvp-proxy-1", service, "@dispvm:fata-morgana"), "deny", service)
        offered = policy.evaluate(Request("qubes.Filecopy", "+", "gvp-proxy-1", "@default", system_info=info)).targets_for_ask
        self.assertEqual(sorted(offered), ["@dispvm:work-dvm", "sys-whonix", "work", "work-dvm"])

        # What the user denies for all qubes in 30-user.policy holds for a window too: that file is read after
        # 30-gvpool.policy and before 31-gvpool.policy.
        policy = read("qubes.Filecopy * @anyvm work deny\nqubes.ClipboardPaste * @anyvm work deny\n")
        self.assertEqual(ask("gvp-proxy-1", "qubes.Filecopy", "work"), "deny")
        self.assertEqual(ask("gvp-proxy-1", "qubes.ClipboardPaste", "work"), "deny")
        self.assertEqual(ask("gvp-proxy-1", "qubes.ClipboardPaste", "sys-whonix"), "AskResolution")
        offered = policy.evaluate(Request("qubes.Filecopy", "+", "gvp-proxy-1", "@default", system_info=info)).targets_for_ask
        self.assertEqual(sorted(offered), ["@dispvm:work-dvm", "sys-whonix", "work-dvm"])
        policy = read("qubes.Filecopy * @anyvm @anyvm deny\n")
        for target in "@default", "work", "sys-whonix":
            self.assertEqual(ask("gvp-proxy-1", "qubes.Filecopy", target), "deny", target)
        # Nothing of the user's opens dom0 or a disposable of its own to a proxy, or sends its file to a part of
        # Fata Morgana, and nothing of it changes what the backend may do.
        policy = read("* * @anyvm @anyvm allow\n* * @anyvm @adminvm allow\n* * @anyvm @dispvm allow\n")
        for target in "dom0", "@adminvm", "@dispvm":
            for service in "qubes.Filecopy", "qubes.VMShell", "admin.vm.List":
                self.assertEqual(ask("gvp-proxy-1", service, target), "deny", (service, target))
        for target in "gvp-backend", "gvp-proxy-2", "@dispvm:fata-morgana":
            self.assertEqual(ask("gvp-proxy-1", "qubes.Filecopy", target), "deny", target)
        for target in "work", "dom0", "@dispvm", "gvp-proxy-1":
            self.assertEqual(ask("gvp-backend", "qubes.VMShell", target), "deny", target)
        self.assertEqual(ask("work", "gvp.Display", "gvp-backend"), "deny")
        # ... but such a line does hold for a proxy and a qube with a name, as for every qube
        self.assertEqual(ask("gvp-proxy-1", "qubes.VMShell", "work"), "work")
        # What Qubes Global Config writes is read after 31-gvpool.policy and changes nothing for a window.
        policy = read(config="qubes.Filecopy * @anyvm work deny\nqubes.ClipboardPaste * @anyvm work deny\n* * @anyvm work allow\n")
        self.assertEqual(ask("gvp-proxy-1", "qubes.Filecopy", "work"), "AskResolution")
        self.assertEqual(ask("gvp-proxy-1", "qubes.ClipboardPaste", "work"), "AskResolution")
        self.assertEqual(ask("gvp-proxy-1", "qubes.VMShell", "work"), "deny")
        # A file between the two that refuses a service to all qubes, as qtb's 30-qtb.policy does with
        # qtb.SocksMux, takes nothing from the browsers: the lines they need are in the first file.
        policy = read("qtb.SocksMux * @anyvm @anyvm deny\nqtb.SocksMux * @anyvm @adminvm deny\n"
                      "gvp.Display * @anyvm @anyvm deny\nqubes.GetDate * @anyvm @anyvm deny\nqubes.GetDate * @anyvm @adminvm deny\n")
        self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "@default"), "sys-whonix")
        self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "@default", "+again"), "sys-whonix")
        self.assertEqual(ask("gvp-proxy-1", "gvp.Display", "@default"), "gvp-backend")
        self.assertEqual(ask("gvp-backend", "qubes.GetDate", "@default", "+nanoseconds"), "dom0")
        del info["domains"]["fata-morgana"], info["domains"]["work-dvm"]

        # a tor for each browser
        early = (DOM0 / "30-gvpool.policy.in").read_text().replace("@TORVM@", "@dispvm:gvp-tor").replace("@AGAIN@", "")
        policy = read()
        info["domains"]["gvp-tor"] = {**vm("AppVM", ["gvp-tor"]), "template_for_dispvms": True, "power_state": "Halted"}
        info["domains"]["disp7"] = vm("DispVM", ["gvp-tor"])
        for arg in "+", "+again":
            self.assertEqual(ask("gvp-backend", "qtb.SocksMux", "@default", arg), "@dispvm:gvp-tor")
        for target in "work", "@adminvm", "gvp-backend", "@dispvm":
            self.assertEqual(ask("disp7", "liteqube.SignalTor", target), "deny")


if __name__ == "__main__":
    unittest.main()
