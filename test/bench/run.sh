#!/bin/bash
# Shows sandboxed browsers through proxy qubes, on emulated Xen.
#   run.sh [--scenario pattern|browser|browser2] [--out DIR]     needs mk-image.sh first
# To see what it does with less memory, for --scenario browser: START_MEM and
# WAITING_MIB, GVP_GROWN (size once a window is open,
# GVP_GROW_AFTER seconds later), GVP_RESERVE (gvpoold's
# --reserve-mib) and GVP_FILL (MiB taken, as by the system of a real template).
# OWN_KERNEL=1 starts the kernel of build.sh, with disks as Qubes has them (mk-disk.sh).
# GVP_OPEN_ONLY=1 ends it when the window is there, to compare how long that takes.
set -euo pipefail
. "$(dirname "$0")/env.sh"
SCENARIO=pattern OUT="$GVP_BUILD/runs/$(date +%Y%m%d-%H%M%S)"
while [ $# -gt 0 ]; do
    case "$1" in
        --scenario) SCENARIO="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        *) sed -n '2,9s/^# //p' "$0"; exit 2 ;;
    esac
done
: "${GVP_SCREEN:=1920x1080}" "${GVP_MEM:=4000}" "${GVP_PROXY_MEM:=64}" "${GVP_READY:=1500}"
IMAGE=backend.erofs TEST=browser.test.sh SESSION_MIB=1200 WAITING_MIB=${WAITING_MIB:-600} SESSIONS=${GVP_GROWN:+3}
if [ "$SCENARIO" = pattern ]; then
    IMAGE=pattern.erofs TEST=pattern.test.sh SESSION_MIB=500 WAITING_MIB=300 SESSIONS=2 GVP_MEM=1800 START_MEM=850
    : "${GVP_WAIT:=600}"
fi
: "${GVP_WAIT:=1500}"    # the browser takes some 650 s to load a page in the emulator
for f in "$GVPOOLD" "$RUNSC_DIR/runsc" "$HERE/init" "$TOP/backend/qubes/gvpool-start"; do
    [ ! "$f" -nt "$GVP_BUILD/$IMAGE" ] || { echo "$f is newer than $IMAGE: run mk-image.sh" >&2; exit 1; }
done
CMDLINE="root=/dev/xvda ro rootfstype=erofs console=hvc0 quiet memhp_default_state=online xen_privcmd.unrestricted ${GVP_RESERVE:+gvp_reserve=$GVP_RESERVE }${GVP_FILL:+gvp_fill=$GVP_FILL }init=/usr/sbin/init"
if [ -n "${OWN_KERNEL:-}" ]; then
    IMAGE=${IMAGE%.erofs}.disk BACKEND_KERNEL=$GVP_BUILD/vmlinuz
    CMDLINE=$(sed -n 's/^ *echo "\(root=[^"]*\) ".*/\1/p' "$TOP/build.sh")
fi
LAYERS="$QTB_BUILD/benchgui/img"
mkdir -p "$OUT"
printf '%s=%q\n' GVP_SCREEN "$GVP_SCREEN" GVP_PROXY_MEM "$GVP_PROXY_MEM" GVP_READY "$GVP_READY" GVP_WAIT "$GVP_WAIT" \
    GVP_GROWN "${GVP_GROWN:-}" GVP_OPEN_ONLY "${GVP_OPEN_ONLY:-}" GVP_GROW_AFTER "${GVP_GROW_AFTER:-0}" GVP_SCENARIO "$SCENARIO" GVP_VOLATILE "${OWN_KERNEL:-}" > "$OUT/gvp.env"
export QEMU_EXTRA="-m $(( GVP_MEM + 2200 ))M ${QEMU_EXTRA:-}"
rc=0
"$QTB/test/xen-harness/run.sh" guest --kernel "$BACKEND_KERNEL" --disk "$GVP_BUILD/$IMAGE" \
    --cmdline "$CMDLINE" --type pvh \
    --mem "${START_MEM:-$GVP_MEM}" --vcpus 2 --name gvp-backend \
    --dom0-layer "$LAYERS/dom0-r43.cpio.gz" --dom0-layer "$LAYERS/dom0-gui.cpio.gz" --dom0-layer "$LAYERS/dom0-wm.cpio.gz" \
    --pre "$HERE/pre.sh" --test "$HERE/$TEST" \
    --file "$QTB/test/e2e/lib-e2e.sh:/bench/lib-e2e.sh" --file "$OUT/gvp.env:/bench/gvp.env" \
    --file "$HERE/lib.sh:/bench/gvp-lib.sh" \
    --file "$HERE/policy:/usr/bin/qrexec-policy-stub" --file "$HERE/../socks.py:/bench/socks.py" \
    --file "$HERE/copy-in.py:/bench/copy-in.py" --file "$HERE/copy-out.py:/bench/copy-out.py" --file "$PROXY_KERNEL:/bench/gvp-proxy.xen" \
    --file "$QTB/torvm/qtb-muxd:/usr/lib/qtb/qtb-muxd" --file "$QTB/torvm/qubes-rpc/qtb.SocksMux:/etc/qubes-rpc/qtb.SocksMux" \
    --qdb "/vm-config/gvp-screen $GVP_SCREEN" --qdb "/vm-config/gvp-pool 1" --qdb "/vm-config/gvp-session-mib $SESSION_MIB" \
    --qdb "/vm-config/gvp-waiting-mib $WAITING_MIB" --qdb "/vm-config/gvp-sessions ${SESSIONS:-0}" \
    --out "$OUT" --timeout $(( GVP_READY * 2 + GVP_WAIT * 6 )) --quiet > "$OUT/host.log" 2>&1 || rc=$?
for f in "$OUT"/results/bench/shots/*.ppm.gz; do
    [ -e "$f" ] && python3 -I "$QTB/test/e2e/tools/shot-check.py" png "$f" "$OUT/$(basename "$f" .ppm.gz).png"
done
cat "$OUT"/results/bench/{memory,open}.txt 2> /dev/null || true
cat "$OUT/results/bench/e2e-results.txt" 2>/dev/null || { echo "no results; see $OUT/host.log" >&2; rc=1; }
echo "exit $rc; logs in $OUT"
exit $rc
