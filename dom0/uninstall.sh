#!/bin/bash
# Removes from dom0 what gvpool's install.sh has made. The template stays
# as it is, and so does every tor qube that install.sh did not make itself.
set -euo pipefail
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
YES=0
if [ "${1-}" = --yes ]; then YES=1; shift; fi
[ $# = 0 ] || die "usage: uninstall.sh [--yes]"
command -v qvm-prefs > /dev/null || die "this is not dom0 of Qubes OS"
stop_all
remove_old
for q in "$GUI" "$BACKEND" "$DVM"; do
    if exists "$q" && managed "$q"; then run qvm-remove --force "$q"; fi
done
remove_tor "$TOR"
remove_tor "$SHARED"
for f in "$AUTOSTART" "$BIN/gvpool-manager" "$POLICY" "$POLICY_LATE"; do
    if [ -e "$f" ] && grep -q "$FILE_MARK" "$f"; then run sudo rm -f "$f"; fi
done
for k in gvp-proxy gvp-tor; do
    # one that had to stay needs its kernel
    if [ "$k" = gvp-tor ] && exists "$SHARED" && [ "$(qvm-prefs "$SHARED" kernel)" = "$k" ]; then continue; fi
    if [ -e "$KERNELS/$k/vmlinuz" ]; then
        run sudo rm -f "$KERNELS/$k/vmlinuz"
        run sudo rmdir "$KERNELS/$k"
    fi
done
echo "Removed."
