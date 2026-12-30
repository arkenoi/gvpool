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
if exists "$SHARED" && qvm-features "$SHARED" "$GUARDS" > /dev/null 2>&1; then
    run qvm-features --unset "$SHARED" "$GUARDS"
    # the guards it has stay: a new one is worse than an old one
fi
for f in "$AUTOSTART" "$BIN/gvpool-manager" "$BIN/gvpool-update" "$POLICY" "$POLICY_LATE"; do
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
if [ -e "$KERNELS/$OWN_KERNEL" ]; then run sudo rm -rf "${KERNELS:?}/$OWN_KERNEL"; fi
echo "Removed."
