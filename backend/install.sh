#!/bin/sh
# Installs the backend into a template (Debian or Fedora with the Qubes
# agents). Run as root in the template, from the unpacked bundle:
#   sh install.sh [--remove]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
DESTDIR=${DESTDIR:-}
LIB=$DESTDIR/usr/lib/gvpool
UNIT=$DESTDIR/etc/systemd/system/gvpool.service
CALL=$DESTDIR/etc/qubes-rpc/gvp.Display
CONF=$DESTDIR/etc/qubes/rpc-config/gvp.Display
MENU=$DESTDIR/usr/share/applications/tor-browser.desktop
SAFER=$DESTDIR/usr/share/applications/tor-browser-safer.desktop
# Without this, Qubes would hand the backend all spare memory; dom0 sets its size.
QUIET=$DESTDIR/etc/systemd/system/qubes-meminfo-writer.service.d/gvpool.conf
ICON=$DESTDIR/usr/share/pixmaps/fata-morgana.svg
WANT=$DESTDIR/etc/systemd/system/multi-user.target.wants/gvpool.service
CLOCK=$DESTDIR/etc/systemd/system/gvpool-clock.timer

[ "$(id -u)" = 0 ] || { echo "install.sh: run as root" >&2; exit 1; }
rm -rf "$LIB.new"
if [ "${1:-}" = --remove ]; then
    rm -rf "$LIB" "$UNIT" "$CALL" "$CONF" "$WANT" "$MENU" "$SAFER" "$ICON" "$QUIET" "$CLOCK"
    echo "removed"
    exit 0
fi
[ -e "$HERE/lib/root.erofs" ] || { echo "install.sh: $HERE is not the unpacked bundle" >&2; exit 1; }
grep -q '^qubes:' "$DESTDIR/etc/group" || { echo "install.sh: this qube has no group qubes" >&2; exit 1; }
[ -x "$DESTDIR/usr/bin/qrexec-client-vm" ] || { echo "install.sh: this qube has no qrexec agent (package qubes-core-agent-qrexec)" >&2; exit 1; }
mkdir -p "$(dirname "$UNIT")" "$(dirname "$CALL")" "$(dirname "$CONF")" "$(dirname "$WANT")" "$(dirname "$MENU")" "$(dirname "$ICON")" "$(dirname "$QUIET")" "$DESTDIR/usr/lib"
cp -a "$HERE/lib" "$LIB.new"
chown -R 0:0 "$LIB.new"
rm -rf "$LIB"
mv "$LIB.new" "$LIB"
install -m 0644 "$HERE/gvpool.service" "$UNIT"
install -m 0644 "$HERE/gvpool-clock.timer" "$CLOCK"
install -m 0644 "$HERE/rpc-config/gvp.Display" "$CONF"
install -m 0644 "$HERE/tor-browser.desktop" "$MENU"
install -m 0644 "$HERE/tor-browser-safer.desktop" "$SAFER"
install -m 0644 "$HERE/fata-morgana.svg" "$ICON"
cat > "$QUIET" <<'E'
[Service]
ExecCondition=/bin/sh -c '! /usr/bin/qubesdb-read -q /vm-config/gvp-pool > /dev/null'
E
ln -sfn /run/gvpool/display.sock "$CALL"
ln -sfn ../gvpool.service "$WANT"
echo "installed; shut this template down, then run install.sh of the dom0 bundle in dom0"
