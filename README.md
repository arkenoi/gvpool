# Fata Morgana

> **This has moved.** Since 2026-12-30 it is the folder
> [`gvpool/` of arkenoi/fata-morgana](https://github.com/arkenoi/fata-morgana/tree/main/gvpool),
> with its whole history. Releases, changes and issues are there; nothing new
> comes here. Old links and commits stay valid.

Disposable Tor Browsers for Qubes OS R4.3 that are already waiting when you
click. In the menu there is one disposable qube, **`fata-morgana`**, with two
shortcuts, **Tor Browser** and **Tor Browser (Safer)**. Each click makes a new instance: a window, a qube
that shows it, a browser that nobody has used, and a tor client of its own in
the tor qube. Closing the window ends all four. The
[front page](https://github.com/arkenoi/fata-morgana) shows how the parts fit
together.

Browser and tor are in different qubes, as with Whonix, but this is built to
be fast and convenient, and **it protects you less than Whonix does**;
"Compared with Whonix" below says where. It has three parts:

* **the GUI proxy**, `fata-morgana`: a unikernel with 64 MiB, one disposable
  per window. The browser does not run in it; it only shows its picture.
* **the backend**, `gvp-backend`: one qube for all browsers, each in a gVisor
  sandbox. It keeps one ready and waiting.
* **tor**, `core-tor-u`: one qube with 96 MiB for all browsers, the unikernel
  of [qubes-mirage-tor](https://github.com/arkenoi/qubes-mirage-tor). Each
  browser is a client of its own there: two never share a circuit. A tor qube
  for each browser, or `sys-whonix`, is possible too.

    dom0          menu: fata-morgana / Tor Browser        qubes-guid
                    |  qvm-run --dispvm, qubes.StartApp      |  GUI protocol, picture (read only)
    disp1234      Mirage unikernel, one per window ----------+
                    |  qrexec gvp.Display, picture (writable)
    gvp-backend   gvpoold -- gVisor sandbox: X server + Tor Browser
                    |  qrexec qtb.SocksMux, from the handout on
    core-tor-u    Mirage unikernel, tor client, one for all browsers

**It is an experiment.** Since 2026-12-30 it has run on one real Qubes system,
with ordinary and onion sites over the live Tor network. What has been tested, and where,
is under "Tests" below.

## What a session is

1. Every browser is started from nothing, never from a checkpoint, so no two
   share random numbers, keys or memory.
2. A waiting browser is frozen and has no way to tor. Both change when its
   window is given out.
3. A browser is given out once. When it is closed, its sandbox and its proxy
   are gone.
4. When the last browser that was used is closed, the backend qube is shut
   down and started again. Until that is done (one start of a qube plus one
   of a browser), a click has to wait.
5. **Tor Browser (Safer)** opens at Tor Browser's own security level Safer: no
   scripts on pages without encryption, no compiler for scripts, and more. The
   waiting browser is started again for that, so it takes some seconds longer.
   The level can be changed in the browser as always, in both.
6. **New Identity** gives the window another sandbox with a browser that nobody
   has used, at the level the window was opened with. Bookmarks and settings
   made in the old one are gone. If that has downloaded a file, or got one from
   another qube, or its security level was changed, the browser stays and
   clears itself up, as Tor Browser does elsewhere. So it does where tor has no
   control port.
7. The search field of the home page uses DuckDuckGo's .onion site; its button
   "Onionize" changes that.
8. The tor qube tells the browsers apart: each has circuits of its own, which
   are closed with it. It runs from the start of the computer on, so the first
   page need not wait for it. (With `--own-tor` a new tor starts at the moment
   the browser is given out and is gone with it; the first page has to wait
   until it has started and fetched the list of relays.)

If a sandbox comes to an end in a way that only an attack explains, no other
browser is opened in that backend. The windows that are open say "CLOSE THIS:
another browser was attacked" in their titles, since they were beside it, and a
further click gives a small window that says so. When all are closed, the
backend is started again from its template, and everything is as before.

When there can be no further browser, a small empty window says why in its
title.

The title of every window begins with "[FM]". The proxy puts it there, so the
browser can neither change it nor leave it out.

## Memory

The backend is as large as the browsers need. With the default of three:

| | the backend qube |
|---|---|
| no window open, one browser waiting | 1.2 GiB |
| one window | 2.4 GiB |
| two | 3.6 GiB |
| three | 4.1 GiB |

`gvpool-manager` in dom0 sets that from the windows that dom0 itself has
started; the backend has no say in it, so a browser that breaks out cannot take
the computer's memory. When a window is opened, Qubes' memory manager takes what
is missing from other qubes, and the window does not wait for it. When one is
closed, its memory goes back after some seconds.

* A session gets at most 1200 MiB. Once the backend has that memory for it, one
  that needs more is ended, and no other.
  `install.sh --session-mib` sets another limit.
* A browser that waits has 600 MiB, and so has one that was just opened, until
  the rest has come. If there is none, dom0 says so. The browser goes on, but
  gets slow when it needs more, until something else is closed. Slow is no
  limit: if it goes on taking memory until the backend has no more, the largest
  browser is ended, and that can be another one.
* If there is not even memory to keep the next browser waiting, a further click
  gives a small window that says so.
* `gvpool-manager` needs `sudo` in dom0 without a password, as Qubes has it. Where
  there is none, `install.sh` gives the backend the whole 4.1 GiB, all the time.
  Where only the manager does not run, no browser is given more than its
  600 MiB, and the same holds for all of them.

## Files

**Into an open browser:** `qvm-copy` (or "Copy to other qube" in the file
manager) in any qube, and choose the window's `disp1234` as the target. The
files are then in `/home/user/QubesIncoming/<qube>`, where the browser's upload
dialog finds them. dom0 asks as for any other qube.

**Out of it:** when a download is complete, a strip at the lower edge of the
window names it. "Send to qube..." there makes dom0 ask for the target, and
the file lands in that qube's `QubesIncoming` as after `qvm-copy`. "Close" removes
the line, not the file.

The question for the clipboard and for files comes from `31-gvpool.policy`,
which dom0 reads after your own `30-user.policy`: what you deny there for all
qubes is denied for these windows too, and what you allow there for all qubes
is allowed. The files of Qubes Global Config (`50-config-...`) are read later,
so what is set there for the clipboard and for copying files does not change
these questions.

* Only files directly in the folder `Downloads` are offered, one at a time.
* 256 MiB may be copied into one session. Its files are in its 1200 MiB of
  memory, downloads too.
* Names must be UTF-8, and symbolic links are not taken.
* Everything is gone when the window is closed. A download that has not been
  sent is not asked about.

Uploading a file is as revealing as it is anywhere else: Tor hides your
address, not what is written in a document.

## Installing

You need the bundles `gvpool-backend.tar.gz` and `gvpool-dom0.tar.gz` (see
"Building"). The installer sets up everything, tor too: if there is no qube
`core-tor-u`, it makes one, connected to the default netvm. A `core-tor-u` that
is there already is used as it is and not changed.

Tor can also run elsewhere:

| | one shared qube, `core-tor-u` (the default) | `--own-tor NETVM` | `--tor sys-whonix` |
|---|---|---|---|
| tor | the client of qubes-mirage-tor in OCaml that nobody has reviewed; an observer can tell it from the usual one | the same | C tor, as in Tor Browser itself |
| for each browser | a client of its own in the one qube: own circuits, the same guard | a tor qube of its own, 96 MiB | own circuits, because the SOCKS names differ |
| if the tor qube is taken over | all browsers' traffic is seen | that of one browser | all browsers' |
| entry guard | kept for 3 to 4 months | the same, for all of them together | kept for months |
| first page | at once | after a start of tor | at once |
| onion sites | yes, v3 | yes, v3 | yes |
| circuit display, `NEWNYM` | yes | yes | no; New Identity still works, by new SOCKS names |
| set up | nothing | nothing | as [`torvm/README.md`](https://github.com/arkenoi/fata-morgana/blob/main/qtb/torvm/README.md) in qtb says |
| browsers at once | 30, gvpool's own maximum; together they have 256 connections and 64 streams through tor | 30 | 2, until the tor qube allows more: see below |

A `core-tor-u` of your own must run an image built from main of
qubes-mirage-tor: release v0.2.0 has neither the service `qtb.SocksMux` nor
onion sites. If it has another name, use `--tor NAME --tor-control`.

**About the guard.** The guard sees your address. Who runs a few of the
relays that can be one gets to see many of your sessions sooner if each picks
at random. C tor keeps one for months for that reason. The unikernel has
nothing to keep it in, so `gvpool-manager` does: it asks the tor qube which
guards it uses, writes up to three into its `kernelopts` (`--guards=...`), and
the next start takes the first of them that is still a guard. After 3 to 4
months another takes its place. The tor qube can only name guards; it cannot
have one that is in use replaced. To begin anew:

    qvm-prefs core-tor-u kernelopts ''
    qvm-features core-tor-u gvpool-guards ''

This is done for a tor qube that the installer has made, and with
`--keep-guards` for a `core-tor-u` that was there before. With `--tor-guard` and
its fingerprint (40 hex digits) you name the only one yourself. Such a guard is
never replaced: when it goes away, no page loads until you name another. Which
one is in use, and whether tor is ready, says

    qvm-run --pass-io --no-gui --service core-tor-u liteqube.TorStatus

For anonymity that matters take `sys-whonix`. It lets a qube have two
browsers; for more, write the number into the file `sessions` beside
`qtb-muxd`, in dom0:

    qvm-run -u root sys-whonix 'echo 30 > /usr/local/lib/qtb/sessions'

**1. The template.** In dom0; the minimal one leaves the most memory for
browsers:

    qvm-template install debian-13-minimal
    qvm-clone debian-13-minimal gvp-template

Copy the backend bundle into it from the qube where you built it, here called
`BUILD` (`qvm-copy gvpool-backend.tar.gz`, target `gvp-template`), then in dom0:

    qvm-run -u root --pass-io gvp-template 'tar -C /var/tmp -xzf /home/user/QubesIncoming/BUILD/gvpool-backend.tar.gz && sh /var/tmp/gvpool-backend/install.sh && rm -r /var/tmp/gvpool-backend'
    qvm-shutdown --wait gvp-template

**2. dom0.** `DIR` is the directory of the bundles in `BUILD`:

    qvm-run --pass-io BUILD 'cat DIR/gvpool-dom0.tar.gz' > gvpool-dom0.tar.gz
    sha256sum gvpool-dom0.tar.gz      # compare with dist/SHA256SUMS
    tar -xzf gvpool-dom0.tar.gz
    ./gvpool-dom0/install.sh --template gvp-template
    # or, if tor is not to reach the network through the default netvm:
    ./gvpool-dom0/install.sh --template gvp-template --shared-tor NETVM
    # or with one of the others:
    ./gvpool-dom0/install.sh --template gvp-template --own-tor NETVM
    ./gvpool-dom0/install.sh --template gvp-template --tor sys-whonix

`--tor-control` is only for a tor qube that has a control port behind
`qtb.SocksMux`. With `sys-whonix` the browser would wait for it and load
nothing.

It makes the qubes below, two policy files, the kernels for the unikernels and
`gvpool-manager`, which is started at login and starts the backend again after
its end. `--help` lists the options, among them the number of sessions. Run it
again to change something, and then name the kind of tor each time; that also
replaces the fixed proxy qubes `gvp-proxy-1`... of the first version.
`uninstall.sh` removes everything but the template, and leaves `core-tor-u` alone if it was there before or other
qubes are connected to it.

`--small-kernel` starts the backend with a kernel of its own instead of dom0's.
It has no modules, no network devices, and only the drivers and interfaces
that the backend uses (`kernel/config`); it is built with clang's check of
calls through pointers, and a mistake that it notices ends the qube. The first
program in it finds the disks as Qubes' own does (`backend/boot`). Its updates
come with new bundles only, not with dom0's, so use it only if you build those
in time. It has run on emulated Xen, never on real Qubes.

At its end the installer names what is older in dom0 than it should be: Xen, the
GUI daemon, the backend's kernel. Update those first.

| qube | class | in the menu | memory with 3 sessions |
|---|---|---|---|
| `fata-morgana` | disposable template of the proxies, no netvm | **yes: Tor Browser, Tor Browser (Safer)** | 64 MiB for each window and one started in advance (`--preload`); 128 MiB for screens over 1920x1080 |
| `core-tor-u` | tor for all browsers; made only if there is none, starts with the computer | no | 96 MiB |
| `gvp-tor` | only with `--own-tor`, in place of it: disposable template of the tor qubes | no | 96 MiB for each open browser |
| `gvp-backend` | named disposable of `gvp-dvm`, no netvm | no | 1236 to 4220 MiB, see "Memory" |

**When something does not work:** `journalctl --user -t gvpool-manager` in
dom0, `/var/log/xen/console/guest-disp1234.log` for a proxy or a tor qube, and
in the backend `journalctl -u gvpool`.

**Updates.** Tor Browser does not update itself here. Build new bundles, then
in dom0:

    gvpool-update --from BUILD DIR    # once: DIR in the qube BUILD has the bundles
    gvpool-update                     # installs both parts, with the options of the last time

dom0 reads a list of fixed form from BUILD (`dist/release.txt`), takes only a
release that is newer than the installed one, and passes the browser's archive
on to the template without looking into it. `--key FILE` makes it ask for a
signature as well (`RELEASE_KEY` in `build.sh`). `gvpool-manager` looks at the
age, too: 35 days after the build it reminds you every day, and after 70 days
the backend is not started any more, because an old browser is the easiest way
in. A release built with `URGENT=1`, which waits in BUILD while that qube runs,
leaves the old one three days. `gvpool-update --anyway 7` allows an old one for
a week. Browsers that are open are never closed for this.

By hand: run `install.sh` in the template, shut it down, and run the one for
dom0. Both parts have to be of the same release. A
new browser may need a system call that the old one did not: before building,
run `test/syscalls.sh everyday`, which names those that are missing from
`backend/daemon/src/syscalls.txt`. The backend's kernel comes from dom0;
gVisor's version is pinned in `build.sh`, twice: the release, and the Go
module of about the same day, of which `build.sh` makes gVisor's two large
programs with `backend/gvisor/*.patch` (`GVISOR=release` takes the release's
own ones). The patch leaves fewer system calls of the qube's kernel to gVisor.
With a newer module, also run `test/local.sh attack`. The proxy's libraries are pinned
there too; for newer ones, put new commits into `OPAM_REPO` and `OVERLAYS` and
run `./build.sh lock`.

## Limits

* One Qubes window per session. Further windows of the browser lie on top of
  each other in it; menus and dialogs are drawn inside it.
* A window can be no larger than the screens were together when the backend
  was started. After connecting a larger monitor, close all browsers once.
* No sound, no camera, no printer.
* More than 64000 bytes of text cannot be copied out of a browser; Qubes'
  clipboard is empty then. That is Qubes' limit for any qube. The feature
  `gui-max-clipboard-size` of `fata-morgana` raises it for new windows, to
  256000 at most, which is also the most that gvpool passes on. Into a browser,
  the limit of the qube that the text comes from counts.
* The short names of SecureDrop sites (`....securedrop.tor.onion`) lead where
  the list in the bundle says, which is as old as the bundle. Tor Browser asks
  for a newer one when it starts, but here it has no way to tor then. If a
  newsroom has a new address since, use that, or build new bundles.
* While there is no connection to the tor qube, the window's title begins with
  "Waiting for the tor qube". The browser asks for one every few seconds
  until it is back. With `--own-tor` that starts a new one; one tor qube for
  all is never started by this when it is off: start it, or open another
  browser, which does. Then load the page again. With a control port Tor
  Browser says so too, in a bar of its own; press its
  button, during the wait or after it, to get the circuit display back.
* The title does not tell whether tor itself is ready. While the unikernel
  still connects to the tor network, pages just take long.
* After a crash of the backend its windows stay, frozen. Closing one ends it
  after 15 seconds.
* No support for a GUI qube (sys-gui); the window is shown by dom0.
* dom0's desktop has to read `/etc/xdg/autostart` (Xfce and KDE do; with i3
  start `gvpool-manager` from its configuration). Without it the first click
  starts the backend and waits for it.

## Compared with Whonix

What is the same: the browser's qube has no network, only a line to the tor
qube, so a browser that is taken over does not learn your address from it.

What is weaker:

* All browsers are in one qube, held apart by gVisor and not by Xen (next
  section). In Whonix, each disposable is a qube.
* Whonix's workstation is hardened and maintained by a team and used by many
  people. This is an experiment that has run on one real Qubes system so far.
* With the unikernel as tor qube, anonymity itself rests on an unreviewed
  tor client. Its traffic differs from that of C tor.
* The browsers' clock is dom0's, which the backend asks for every ten minutes:
  all your browsers show websites the same small error. Whonix sets a clock of
  its own, over Tor.
* No Tor Browser updates by themselves: an old browser stays old until you
  build new bundles.

This project is not connected with Whonix or the Tor Project.

## Security compared with a disposable per browser

* A web page that takes over the browser is inside gVisor: its system calls
  are answered by gVisor's own kernel, and only those that Tor Browser and its
  X server need, by an exact list; the others end with an error before that
  kernel looks at them. In the backend qube it is an ordinary process: with a
  user id that no other session has, in namespaces of its own, without
  network, behind a seccomp filter. It opens no files: what the browser reads
  is one image, which gVisor was given open and for reading only, and what the
  browser writes is in its own memory and is never run as a program. All file
  systems of the qube are for reading only there. No part of gVisor is root of
  the qube, not even while it sets a sandbox up, and the qube's disks are closed
  to the sessions and to the daemon that starts them. That daemon is no root
  either: it may start processes as users of its own range, and end them. What
  a proxy or a browser says is read by a process for each window that has no
  rights, no files and no network. **Behind it is one Linux kernel for all open
  browsers: a hole in that, reachable through the filter, gives access to
  every one of them.** With one qube per browser it would take a hole in Xen.
* The backend cannot reach dom0's GUI daemon. A proxy reads its messages,
  checks each and writes new ones. It never looks at the picture.
* The backend has no network. Its only way out is the policy's single line to
  the tor qube, and a waiting session does not have even that. Besides that it
  may only ask dom0 for the time.
* The proxies are OCaml without an operating system. They hold no secrets and
  see what is typed into their own browser, nothing else.

If one browser compromising another matters more to you than memory, use one
disposable per browser.

## Building

    sudo QTB_IMAGE=/path/to/qtb-root.img TOR_KERNEL=/path/to/qubes-tor.xen ./build.sh

`qtb-root.img` comes from the build of
[qtb](https://github.com/arkenoi/fata-morgana/tree/main/qtb) and contains Tor Browser. `qubes-tor.xen`
is the image of qubes-mirage-tor, built from its main; it
can be left out, and then the installer cannot make a tor qube, only use one
that is there. The header of
`build.sh` lists what else the machine needs. The result is in
`~/.cache/gvpool-build/dist`.

## Tests

| what | how | where |
|---|---|---|
| message formats, limits, rectangles | `cargo test` in `backend/` | anywhere |
| daily use of the real browser: typing, layouts, clipboard, menus, resizing, full screen, closing | `sudo test/local.sh everyday` | real gVisor, simulated proxy |
| circuit display, new circuit, New Identity, level Safer, with the code of the tor unikernel and a played tor network | `sudo TOR_MUXD=... test/local.sh control` | the same |
| the tor qube is off, comes, goes with a page open, comes back | `sudo TOR_MUXD=... test/local.sh restart`, and `restart plain` without a control port | the same |
| every picture after hundreds of resizes | `sudo test/local.sh pattern 300` | the same |
| the list of system calls against what a session does | `sudo test/syscalls.sh everyday`, or another test of `local.sh` | the same |
| what each part may do in the qube, and what happens when a sandbox is broken | `sudo test/local.sh attack` | the same, with a small program in place of the browser |
| files in and out: checksum, limits, refusal, a second attempt, the strip in a resized window | `sudo test/local.sh files` | the same, with a small program in place of the browser |
| manager in dom0 | `test/manager.py` (1) | R4.3's client library, simulated qubesd |
| installers | `sudo test/install.py` (1) | R4.3's `qvm-*` tools, simulated qubesd |
| policy | `test/install.py PolicyTest` (1) | R4.3's policy parser |
| everything together: proxies, two sessions, handout, input, resizing, page loads, a third one that is refused, one without a backend, memory that nobody cleared, a file copied in, a program that takes all memory it can get, a user of its own for every sandbox, dom0's daemon restarted, the end | `test/bench/run.sh` (2) | Xen in QEMU with R4.3's qubes-guid, qrexec and qubesdb |
| the tor unikernel's service through qrexec, before it has a tor network | `TOR_KERNEL=... test/bench/tor.sh` (2) | the same Xen, without a network |

(1) with `PYTHONPATH` leading to R4.3's `qubes-core-admin-client` and
`qubes-core-qrexec`, and to `xcffib` and `python-xlib`. (2) needs qtb's bench,
looked for in `../fata-morgana/qtb` unless `QTB` says otherwise, and
`test/bench/mk-image.sh`. In place of the browser it shows a still
picture, which can be compared exactly; `--scenario browser` shows Tor Browser
and takes a quarter of an hour. `--scenario browser2`, with two of them, has
not been seen through to its end: the emulator is too slow for it, and once
the emulated Xen crashed.

[`docs/testing.md`](docs/testing.md) has every command from an empty machine
to the checks on a real Qubes system.

On one real Qubes R4.3 system (2026-12-30): installing, the start of the
backend, opening the browser from the menu, ordinary sites and onion sites over
the live Tor network, the latter with one shared `core-tor-u`.

Not tested on a real system yet: the installer making `core-tor-u`,
preloading, files to and from another qube (R4.3's
`qfile-agent` and the code of `qfile-unpacker` have copied to and from a session
in both directions, without qrexec between them), the clipboard (tested up to
the bridge, not through dom0), several monitors, suspend and resume, and all
timings on real Xen.

Measured with real gVisor on a 4-core cloud machine **without Xen**, with a
stand-in for tor on the same machine:

| | |
|---|---|
| preparing a browser, in the background | 4.5 to 7 s, 5 s of CPU time |
| first picture of a waiting browser after the handout | 9 ms |
| page title after the first key of the address | 0.7 to 1.2 s |
| answer to a resize | 4 to 20 ms |
| memory of one browser, idle | about 370 to 400 MiB with one tab, 570 to 600 MiB with four (*) |

(*) 330 and 530 MiB were measured before each session got its own copy of the
browser's data; the copy added 36 to 67 MiB in the pattern scenario on Xen.

From a click to the window, dom0's part comes on top: a disposable that was
started in advance is resumed, or a new one starts, and qubes-guid has to start
and connect. On the emulated Xen all of it takes 3 to 4 s, most of which is
the emulation; what it is on real hardware is not known.

`docs/design.md` describes how the parts work together.

## Licence

MIT for this project's own files. The two patches for Mirage libraries have the
licences of those, and the built bundles contain the work of many others: see
[THIRD-PARTY.md](THIRD-PARTY.md).
