#!/bin/bash
# Builds images of the backend qube for the bench in $GVP_BUILD:
#   mk-image.sh ROOT       ROOT: the sessions' root file system, lib/root.erofs of the bundle
# backend.erofs has Tor Browser in the sessions, pattern.erofs has qtb-pattern
# and a small client that loads pages.
#
# Userland of this host plus the release4.3 Qubes agents of qtb's bench.
set -euo pipefail
SESSION_ROOT="${1:?usage: mk-image.sh ROOT}"
. "$(dirname "$0")/env.sh"
BENCH="$HERE"
. "$QTB/test/e2e/env.sh"
. "$QTB/test/e2e/lib-image.sh"
ROOT="$GVP_BUILD/bench-root"
rm -rf --one-file-system "${ROOT:?}"
mkdir -p "$ROOT"/{proc,sys,dev,run,tmp,root,etc/qubes-rpc,etc/qubes/rpc-config,var} "$ROOT"/usr/{bin,sbin,lib/gvpool,lib64}
for d in bin sbin lib lib64; do ln -s "usr/$d" "$ROOT/$d"; done
ln -s ../run "$ROOT/var/run"
ln -s ../run/log "$ROOT/var/log"
BB="$(command -v busybox)"
install -m 0755 "$BB" "$ROOT/usr/bin/busybox"
for a in $("$BB" --list); do [ -e "$ROOT/usr/bin/$a" ] || ln -s busybox "$ROOT/usr/bin/$a"; done
copy_glibc_extras "$ROOT"
export IMAGE_LIBPATH="$CORE_R43/sysroot/usr/lib:$CORE_R43/guest/usr/lib"
cp -a "$CORE_R43/guest/." "$ROOT/"
for b in usr/bin/qubesdb-cmd usr/bin/qubesdb-daemon usr/lib/qubes/qrexec-agent usr/bin/qrexec-client-vm; do
    copy_elf "$ROOT" "$CORE_R43/guest/$b" "/$b"
done
copy_elf "$ROOT" "$(realpath "$(command -v setpriv)")" /usr/sbin/setpriv
install -m 0755 "$HARNESS/tools/bt" "$ROOT/usr/bin/bt"
install -m 0755 "$BENCH/init" "$ROOT/usr/sbin/init"
install -m 0755 "$GVPOOLD" "$TOP/backend/qubes/gvpool-start" "$ROOT/usr/lib/gvpool/"
cp -aL "$RUNSC_DIR/runsc" "$RUNSC_DIR/gvisor-bin" "$ROOT/usr/lib/gvpool/"
ln -s /run/gvpool/display.sock "$ROOT/etc/qubes-rpc/gvp.Display"
install -m 0644 "$TOP/backend/qubes/rpc-config/gvp.Display" "$ROOT/etc/qubes/rpc-config/gvp.Display"
printf 'root:x:0:0:root:/root:/bin/sh\nuser:x:1000:1000:user:/tmp:/bin/sh\n' > "$ROOT/etc/passwd"
printf 'root:x:0:\nqubes:x:98:user\nuser:x:1000:\n' > "$ROOT/etc/group"
pack() {
    rm -f "$1"
    mkfs.erofs -T 0 "$1" "$ROOT" > "$GVP_BUILD/mkfs.log" 2>&1 || { tail -5 "$GVP_BUILD/mkfs.log" >&2; exit 1; }
    ls -la "$1"
}
SESSIONS="$ROOT/usr/lib/gvpool/root.erofs"
install -m 0644 "$SESSION_ROOT" "$SESSIONS"
pack "$GVP_BUILD/backend.erofs"

# The same with another program, and without the browser's 600 MiB.
TOP_LAYER="$GVP_BUILD/pattern-layer"
rm -rf "${TOP_LAYER:?}"
mkdir -p "$TOP_LAYER"/{etc/qtb,gvp/bin,opt/tor-browser/Browser/TorBrowser/Data}
# overlayfs: hides what /opt has, but for the directory that a session mounts on
python3 -I -c 'import os, sys; os.setxattr(sys.argv[1], "trusted.overlay.opaque", b"y")' "$TOP_LAYER/opt"
touch "$TOP_LAYER/etc/qtb/browser.env"
install -m 0755 "$E2E_STAGE/tools/usr/bin/qtb-pattern" "$TOP_LAYER/gvp/bin/"
rustc --edition 2021 -O --target x86_64-unknown-linux-musl -o "$TOP_LAYER/gvp/bin/probe" "$BENCH/probe.rs"
printf '%s\n' / /gvp/bin/probe /gvp/lib/ld-linux-x86-64.so.2 --library-path /gvp/lib /gvp/bin/qtb-pattern -g 1400x900+0+0 -t 'Tor Browser' \
    > "$TOP_LAYER/etc/qtb/browser.cmd"
W="$GVP_BUILD/pattern-root"
mkdir -p "$W"/{browser,pattern}
trap 'umount "$W/pattern" "$W/browser" 2> /dev/null || true' EXIT
mount -o loop,ro "$SESSION_ROOT" "$W/browser"
mount -t overlay overlay -o "ro,lowerdir=$TOP_LAYER:$W/browser" "$W/pattern"
rm "$SESSIONS"
mkfs.erofs --quiet "$SESSIONS" "$W/pattern"
chmod 0644 "$SESSIONS"
pack "$GVP_BUILD/pattern.erofs"
