#!/bin/bash
# Runs a test against real gVisor sessions on this machine, without Xen.
#   sudo test/local.sh everyday         Tor Browser: everyday.py
#   sudo test/local.sh control          Tor Browser and a control port: control.py
#   sudo test/local.sh restart [plain]  the tor qube goes and comes: restart.py
#   sudo test/local.sh pattern [COUNT]  a still picture, resized: pattern.py
#   sudo test/local.sh files            files in and out: files.py
#   sudo test/local.sh attack           what each part may do; a sandbox is broken: attack.py
#
# Needs what build.sh has made (steps backend, gvisor, root) in $GVP_BUILD and
# QTB_IMAGE as build.sh does; pattern, files and attack also need bench/mk-image.sh to have run,
# and control and restart TOR_MUXD: _build/default/unix/regress/muxd.exe of qubes-mirage-tor
# (dune build ./unix). SHOTS=DIRECTORY keeps the screenshots. UNIT=1 runs gvpoold
# as gvpool.service says, which needs systemd, and tries some of its rules.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/bench/env.sh"
QTB_IMAGE=${QTB_IMAGE:-$QTB_BUILD/dist/qtb-root.img}
MODE=${1:-everyday}
case $MODE in
    everyday | control | restart) layers=$GVP_BUILD/layer ;;
    pattern | files | attack) layers=$GVP_BUILD/pattern-layer:$GVP_BUILD/layer ;;
    *) sed -n '2,/^set /s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
shift || true

W=$(mktemp -d /run/gvp-test.XXXXXX)
# /run may be mounted noexec, and then no program of an image there can be mapped
mount -t tmpfs -o nosuid,nodev,exec,mode=0711 gvp-test "$W"
group=$W/cg/gvpool-${W##*.}
pids=() unit='' programs=$W
# shellcheck disable=SC2317
end() {
    # first: what waits for its end is a job of this shell too
    [ -z "$unit" ] || systemctl stop "$unit"
    [ -n "$unit" ] || pkill -KILL -u $ID -f "^$GVPOOLD .*$W/" || true
    [ ${#pids[@]} = 0 ] || kill "${pids[@]}" 2> /dev/null || true
    wait || true
    for g in "$group"/session-*/cgroup.kill; do [ ! -e "$g" ] || echo 1 > "$g"; done
    sleep 0.5
    find "$group" -mindepth 1 -depth -type d -exec rmdir {} + 2> /dev/null || true
    [ -n "$unit" ] || rmdir "$group" || true
    for m in "$W/cg" "$W/root" "$W/image"; do umount "$m" 2> /dev/null || true; done
    # never into something that is still mounted
    if grep -q " $W/" /proc/mounts; then echo "still mounted under $W" >&2; else umount "$W" && rmdir "$W"; fi
    [ "$programs" = "$W" ] || rm -rf "${programs:?}"
}
trap end EXIT
# gvpoold is no root here either
RIGHTS=-all,+setuid,+setgid,+kill ID=61977
mkdir "$W"/{image,root,cg,run,grants,shots}
if [ "$MODE" = files ]; then
    # a "browser" that downloads what it finds in the folder of files copied in
    mkdir -p "$W/files"/{etc/qtb,gvp/bin}
    install -m 0755 "$(command -v busybox)" "$W/files/gvp/bin/"
    install -m 0755 "$HERE/../files.sh" "$W/files/gvp/bin/"
    printf '%s\n' / /gvp/bin/busybox sh /gvp/bin/files.sh > "$W/files/etc/qtb/browser.cmd"
    layers=$W/files:$layers
fi
muxd=$QTB/torvm/qtb-muxd runsc=${RUNSC:-$RUNSC_DIR/runsc}
if [ "${UNIT-}" = 1 ]; then
    # the unit sees no home directories, where these may be; in the qube they are in /usr/lib
    programs=$(mktemp -d /usr/local/lib/gvp-test.XXXXXX)
    chmod 755 "$programs"
    cp -r "$(dirname "$runsc")" "$programs/gvisor"
    cp "$GVPOOLD" "$muxd" ${TOR_MUXD:+"$TOR_MUXD"} "$programs/"
    chmod -R a+rX "$programs"
    GVPOOLD=$programs/${GVPOOLD##*/} runsc=$programs/gvisor/${runsc##*/} muxd=$programs/${muxd##*/}
    TOR_MUXD=${TOR_MUXD:+$programs/${TOR_MUXD##*/}}
fi
mount -o loop,ro "$QTB_IMAGE" "$W/image"
mount -t overlay overlay -o "ro,lowerdir=$layers:$W/image" "$W/root"
mkfs.erofs --quiet "$W/root.erofs" "$W/root"
mount -t cgroup2 none "$W/cg"

control=() tor="$muxd --verbose --socks $W/tor.sock"
if [ "$MODE" = control ] || [ "$MODE" = restart ]; then
    port=$((20000 + RANDOM % 10000))
    control=(--tor-control)
    tor="$(realpath "${TOR_MUXD:?}") 127.0.0.1:$port"
    export MUXD_VERBOSE=1
fi
if [ "$MODE" = restart ]; then
    if [ "${1-}" = plain ]; then control=(); fi
    # a call to a qube that may be off, as qrexec-client-vm and dom0 treat it
    printf '#!/bin/sh\necho "tor call $$: $1" >&2\n[ ! -e %s ] || { echo "Request refused" >&2; exit 126; }\nexec %s\n' \
        "$W/tor-off" "$tor" > "$programs/tor"
    chmod +x "$programs/tor"
    tor="$programs/tor qtb.SocksMux"
fi
python3 -I "$HERE/../socks.py" "$W/tor.sock" "$W/socks.log" > "$W/socks.err" 2>&1 &
pids+=($!)
gvpoold=("$GVPOOLD" --screen 1920x1080 --root "$W/root.erofs" --run "$W/run" --runsc "$runsc" --listen "$W/run/display.sock"
    --no-memory-limit --fake-grants "$W/grants" ${SESSION_LOG:+--session-log "$SESSION_LOG"} --recycle "${control[@]}" --tor-command "$tor")
[ -z "${SESSION_LOG-}" ] || chmod 1777 "$SESSION_LOG"
chmod 1777 "$W/shots"
until [ -S "$W/tor.sock" ]; do sleep 0.1; done
chmod 666 "$W/tor.sock"
if [ "${UNIT-}" = 1 ]; then
    unit=gvp-test-${W##*.}.service
    # a stand-in for the tor qube is no other qube, but a program below gvpoold that needs a network
    [ ${#control[@]} = 0 ] && [ "$MODE" != restart ] && network='' || network='PrivateNetwork|RestrictAddressFamilies|'
    # What is different: the directory for all it does, which the tests look into, and what starts and ends the qube.
    {
        sed -E "/^(${network}ExecCondition|ExecStart|ExecStartPost|ExecStopPost|RuntimeDirectory|RuntimeDirectoryMode|Restart|RestartSec)=/d; /^\\[Install\\]/,\$d" "$TOP/backend/qubes/gvpool.service"
        printf 'RuntimeDirectory=%s\nRuntimeDirectoryMode=0711\nStandardOutput=append:%s\nStandardError=inherit\nReadWritePaths=%s %s\n' "${W#/run/}/run" "$W/log" "$W/grants" "${SESSION_LOG-}"
        printf 'Environment=MUXD_VERBOSE=1\nExecStart='
        printf '"%s" ' "${gvpoold[@]}"
        echo
    } > "/run/systemd/system/$unit"
    getent group qubes > /dev/null || groupadd --system qubes
    systemctl daemon-reload
    group=$W/cg/system.slice/$unit
    touch "$W/log"
    systemctl start "$unit" || { journalctl -u "$unit" | tail -n 20; cat "$W/log"; exit 1; }
    (while systemctl is-active --quiet "$unit"; do sleep 0.2; done; systemctl show -p ExecMainStatus --value "$unit" > "$W/over") &
else
    chown $ID "$W/run"
    mkdir "$group"
    chown $ID "$group" "$group"/cgroup.{procs,subtree_control}
    (
        (
            echo 0 > "$group/cgroup.procs"
            exec setpriv --reuid=$ID --regid=$ID --clear-groups --inh-caps=$RIGHTS --ambient-caps=$RIGHTS --bounding-set=$RIGHTS --no-new-privs "${gvpoold[@]}" --cgroup "$group"
        ) > "$W/log" 2>&1 && rc=0 || rc=$?
        echo $rc > "$W/over"
    ) &
fi
until [ -S "$W/run/display.sock" ]; do
    [ ! -e "$W/over" ] || { cat "$W/log" "$W/socks.err" >&2; exit 1; }
    sleep 0.1
done
rc=0
if [ "${UNIT-}" = 1 ]; then
    disk=$(lsblk -lnpo NAME,TYPE | awk '$2 == "disk" { print $1; exit }')
    # reads from it, in the group $1 if there is one
    # shellcheck disable=SC2317
    look() { bash -c '[ -z "$2" ] || echo $$ > "$2/cgroup.procs"; head -c 1 "$1" 2>&1 > /dev/null' - "$disk" "$1"; }
    until [ -d "$group/session-1" ] || [ -e "$W/over" ]; do sleep 0.1; done
    mkdir "$group/probe"
    if look '' && ! said=$(look "$group/probe") && [[ $said == *"not permitted"* ]]; then echo "ok   nothing beside or below gvpoold opens $disk"
    else echo "FAIL $disk can be opened beside gvpoold, or by nobody: ${said-}"; rc=1; fi
    rmdir "$group/probe"
fi
case $MODE in
    everyday)
        touch "$W/socks.log"
        timeout 200 python3 "$HERE/../everyday.py" "$W/run/display.sock" "$W/grants" "$W/socks.log" "$W/shots" || rc=$? ;;
    control) timeout 200 python3 "$HERE/../control.py" "$W/run/display.sock" "$W/grants" "$W/log" "$W/shots" "$port" || rc=$? ;;
    restart)
        timeout 200 python3 "$HERE/../restart.py" "$W/run/display.sock" "$W/grants" "$W/log" "$W/shots" "$port" "$W/tor-off" ${#control[@]} || rc=$? ;;
    files) timeout 100 python3 "$HERE/../files.py" "$W/run/display.sock" "$W/grants" "$W/shots" || rc=$? ;;
    attack) timeout 100 python3 "$HERE/../attack.py" "$W/run/display.sock" "$W/grants" "$W/log" "$W/over" || rc=$? ;;
    pattern) timeout 600 python3 "$HERE/../pattern.py" "$W/run/display.sock" "$W/grants" "$@" || rc=$? ;;
esac
cat "$W/log"
if [ -n "${SHOTS-}" ]; then cp "$W"/shots/* "$SHOTS/" || true; fi
exit "$rc"
