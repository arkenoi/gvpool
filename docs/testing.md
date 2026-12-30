# From an empty machine to a tested release

Every command, in order. Steps 1 to 6 need a Debian or Ubuntu qube with
network, root, 40 GB of disk and 8 GB of memory; no Xen and no KVM. Step 7
needs dom0 of a Qubes R4.3 machine. Steps 2 and 3 can run at the same time.

Until now nobody has run this list as a whole. Write down where it is wrong.

## 1. Sources

All in one directory, because the parts look for each other there:

    mkdir -p ~/fm && cd ~/fm
    git clone https://github.com/arkenoi/fata-morgana
    git clone https://github.com/arkenoi/qubes-mirage-tor
    git clone https://github.com/arkenoi/gvpool

## 2. qtb: the image with Tor Browser, and the Xen bench

    cd ~/fm/fata-morgana/qtb
    ./fetch.sh
    ./build.sh --check             # names what the machine lacks
    sudo QTB_BUILD=$HOME/.cache/qtb-build ./build.sh
    test/xen-harness/run.sh build && test/xen-harness/run.sh selftest
    test/e2e/mk-dom0-layers.sh     # dom0 of the bench, with R4.3's qubes-guid
    test/e2e/build-tools.sh        # qtb-pattern and others

Result: `~/.cache/qtb-build/out/qtb-root.img`.

## 3. The tor unikernel

A checkout of **main**: release v0.2.0 has no `qtb.SocksMux` and no onion sites.

    cd ~/fm/qubes-mirage-tor
    scripts/bootstrap-toolchain.sh && scripts/build-libseccomp.sh
    . scripts/env.sh
    scripts/vendor-tcpip.sh && scripts/vendor-tls.sh
    dune build ./unix              # among them muxd.exe, needed in step 5

then the image as "Build" in its README says. Result:
`unikernel/dist/qubes-tor.xen`.

## 4. gvpool

    cd ~/fm/gvpool
    (cd backend && cargo test --locked)
    export QTB_BUILD=$HOME/.cache/qtb-build GVP_BUILD=$HOME/.cache/gvpool-build
    export QTB_IMAGE=$QTB_BUILD/out/qtb-root.img
    export TOR_KERNEL=$HOME/fm/qubes-mirage-tor/unikernel/dist/qubes-tor.xen
    export TOR_MUXD=$HOME/fm/qubes-mirage-tor/_build/default/unix/regress/muxd.exe
    KEEP=QTB_BUILD,GVP_BUILD,QTB_IMAGE,TOR_KERNEL,TOR_MUXD,HOME,PATH
    sudo --preserve-env=$KEEP ./build.sh

`sudo` may replace `PATH`; if it does not find `cargo` or `opam`, run
`sudo --preserve-env=$KEEP env PATH="$PATH" ./build.sh`. If it says that nobody
clears the .bss of `qubes-tor.xen`, that image is older than the fix in
qubes-mirage-tor: build it again. Result: two bundles in `$GVP_BUILD/dist`.

## 5. Without Xen: real gVisor, real browser

The images for the bench are also needed by `pattern`, `files` and `attack`:

    mkdir -p /tmp/bundle && sudo tar -C /tmp/bundle -xzf $GVP_BUILD/dist/gvpool-backend.tar.gz
    sudo --preserve-env=$KEEP test/bench/mk-image.sh /tmp/bundle/gvpool-backend/lib/root.erofs

These can run at the same time where there is memory for it (2 GB each):

    for t in everyday control restart 'restart plain' 'pattern 300' files attack; do
        echo "== $t"; sudo --preserve-env=$KEEP test/local.sh $t; echo "exit $?"
    done

Every line must begin with `ok`, every exit be 0. `SHOTS=DIR` keeps pictures.
`UNIT=1` runs gvpoold as systemd does by gvpool.service, with all its rules.

A new Tor Browser can need a system call that `syscalls.txt` lacks, and then
gets an error for it. `sudo --preserve-env=$KEEP test/syscalls.sh everyday` (or
another of the tests) names such calls; with `--write` it adds them. Then build
the backend again and repeat the tests above.

## 6. dom0's side, and everything on emulated Xen

The installers, the manager and the policy need R4.3's Python packages
`qubesadmin`, `qrexec`, `xcffib` and `Xlib` on `PYTHONPATH`, here from
checkouts of the tags that dom0 has:

    pip install --target ~/fm/py xcffib python-xlib pyyaml lxml setuptools
    git clone -b release4.3 https://github.com/QubesOS/qubes-core-admin-client ~/fm/admin-client
    git clone -b release4.3 https://github.com/QubesOS/qubes-core-qrexec ~/fm/qrexec
    (cd ~/fm/admin-client && PYTHONPATH=~/fm/py python3 setup.py egg_info)    # its tools ask for their version
    export PYTHONPATH=$HOME/fm/py:$HOME/fm/admin-client:$HOME/fm/qrexec
    sudo --preserve-env=PYTHONPATH python3 test/install.py    # with the policy
    python3 test/manager.py

    sudo --preserve-env=$KEEP test/bench/run.sh
    sudo --preserve-env=$KEEP test/bench/run.sh --scenario browser    # a quarter of an hour
    sudo --preserve-env=$KEEP test/bench/tor.sh

If a branch `release4.3` does not exist, take the newest tag `v4.3.*`. Of the
files, the bench covers only copying in; sending them out is part of step 7.

## 7. On a real Qubes system

Install as the README says ("Installing"), without an option for tor. Before that,
make sure nothing in use has the names `fata-morgana`, `gvp-backend`,
`gvp-dvm` or `gvp-template`; `install.sh` refuses qubes that it did
not make. A `core-tor-u` that is there already is used and must
stay as it is. `uninstall.sh` takes everything back. Then, in this order:

| do | expect | if not |
|---|---|---|
| look at the menu | one entry, `fata-morgana`, with Tor Browser | `qvm-features fata-morgana` |
| wait, `qvm-ls` | one `disp...` of `fata-morgana`, paused | qubesd's log: `journalctl -u qubesd` |
| click, with a watch | a window; write down the time, also for a click right after it | `/var/log/xen/console/guest-disp....log` |
| `qvm-ls --fields NAME,MEMORY gvp-backend`, before the first window, with one, with two, and after closing one | about 1240, 2440, 3640, 2440 MiB, each within some seconds | `journalctl --user -t gvpool-manager` |
| `qvm-ls` | `core-tor-u` runs, and there is only one | `journalctl -u gvpool` in `gvp-backend` |
| `qvm-run --pass-io --no-gui --service core-tor-u liteqube.TorStatus` | "ready", within 5 minutes of its first start | `/var/log/xen/console/guest-core-tor-u.log` |
| open https://check.torproject.org | "Congratulations"; write down the time to the first page | the same log |
| open an onion site, for instance https://duckduckgogg42xjoc72x3sjasowoarfbgcmvfimaftt6twagswzczad.onion | the page | the same log |
| a second window, check.torproject.org | usually another address; other circuits in the circuit display | |
| in `work`: `qvm-copy FILE`, target the window's `disp...` | the strip names the folder; upload dialog finds the file | dom0: `journalctl -t qrexec-policy-daemon` |
| the same with a folder, and with 200 MB | the window still reacts while it runs | |
| the same file again | `qvm-copy` says that it exists | |
| download a file | after about 2 s the strip offers it | |
| "Send to qube...", refuse in dom0 | the strip says refused, the button is back | |
| again, choose `work` | "was sent"; `sha256sum` equal on both sides | |
| copy and paste text in and out, Ctrl+Shift+C and V | works; dom0 asks only when pasting out of the browser | |
| close the windows | their `disp...` are gone within seconds, `gvp-backend` restarts | `journalctl --user -t gvpool-manager` |
| suspend, resume, click | a window with a working browser | |
