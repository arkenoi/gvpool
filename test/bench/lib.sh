# shellcheck shell=dash
# For the dom0 side of the bench's tests.
#
# proxy_start and hand_out do by hand what qubesd and qvm-run --dispvm do for
# the menu entry of fata-morgana: create a proxy qube (here in advance, as with
# preload-dispvm-max), start qubes-guid for it and call qubes.StartApp in it.
. /bench/lib-e2e.sh
. /bench/gvp.env

BACKEND=$GUEST_NAME
BACKEND_LOG=/var/log/xen/console/guest-$BACKEND.log
POLICY=/var/log/qubes/policy.log

console() { echo "/var/log/xen/console/guest-$1.log"; }
says() { grep -qE "$2" "$(console "$1")" 2>/dev/null; }
gone() { ! xl domid "$1" > /dev/null 2>&1; }
calls() { grep -sc "$1" "$POLICY" || [ -e "$POLICY" ] || echo 0; }     # before the first call there is no file

# proxy_start NAME: what qubesd does for a PVH qube without a netvm
proxy_start() {
    local name=$1 uuid cfg id
    uuid=$(cat /proc/sys/kernel/random/uuid) cfg=/run/bench/$1.cfg
    cat > "$cfg" <<C
name = "$name"
type = "pvh"
uuid = "$uuid"
kernel = "/bench/gvp-proxy.xen"
cmdline = "-l *:info"
memory = $GVP_PROXY_MEM
maxmem = $GVP_PROXY_MEM
vcpus = 1
tsc_mode = "native"
on_poweroff = "destroy"
on_reboot = "destroy"
on_crash = "destroy"
C
    mark_save "create-$name"
    xl create -p "$cfg" > "$BLOG/xl-create-$name.log" 2>&1 || { tail -5 "$BLOG/xl-create-$name.log"; return 1; }
    id=$(xl domid "$name")
    bt follow "${name#gvp-}" "$(console "$name")" &
    qubesdb-daemon "$id" "$name" || return 1
    qubesdb-write -d "$name" /name "$name" /type AppVM /default-user user /qubes-gui-domain-xid 0 /keyboard-layout us++ || return 1
    xl unpause "$name"
    QREXEC_STARTUP_TIMEOUT=300 qrexec-daemon -p /usr/bin/qrexec-policy-stub -u "$uuid" -- "$id" "$name" user \
        2> "$BLOG/qrexec-daemon-$name.log" || { cat "$BLOG/qrexec-daemon-$name.log"; return 1; }
    mark_save "qrexec-$name"
}

# start_app NAME: the call lasts as long as the browser
start_app() {
    qrexec-client -d "$1" "DEFAULT:QUBESRPC qubes.StartApp+tor-browser dom0" < /dev/null > "$BLOG/app-$1.txt" 2>&1
    echo $? > "$BLOG/app-$1.code"
}

# hand_out NAME: a browser is wanted; sets window. A second time for the same
# proxy: only dom0's GUI daemon is started again.
hand_out() {
    local before t0
    before=$(e2e_browser_windows | cut -d' ' -f1)
    t0=$(e2e_now)
    if [ ! -e "$BLOG/app-$1.txt" ]; then start_app "$1" & fi
    GUEST_NAME=$1 e2e_guid_start "$(xl domid "$1")"
    window=""
    new_window() {
        window=$(e2e_browser_windows | cut -d' ' -f1 | grep -vxF "${before:-none}" | tail -1)
        [ -n "$window" ]
    }
    wait_until "$GVP_WAIT" new_window || return 1
    e2e_result "window.$1" "$(awk -v a="$t0" -v b="$(e2e_now)" 'BEGIN { printf "%.1f", b - a }') s"
    qtb-xprobe watch -w "$window" -t "$GVP_WAIT" -c 8
}
set_mib() {
    xenstore-write "/local/domain/$(xl domid "$BACKEND")/memory/static-max" $(($1 << 10)) && xl mem-set "$BACKEND" "$1m"
}
# where the backend's memory is, in MiB
memory_now() {
    qrun root 'head -999 /proc/meminfo /sys/fs/cgroup/gvpool/*/memory.current /sys/fs/cgroup/gvpool/*/memory.stat /sys/fs/cgroup/gvpool/*/memory.events /sys/fs/cgroup/gvpool/*/memory.pressure' \
        < /dev/null 2>&1 | awk -v at="$1" '
        /^==>/ { n = split($2, p, "/"); f = p[n]; g = f == "meminfo" ? "qube" : p[n - 1]; next }
        f == "meminfo" && /^(MemTotal|MemFree|MemAvailable|Cached|AnonPages|Shmem|Slab|SUnreclaim|KernelStack|PageTables):/ { o[g] = o[g] " " $1 int($2 / 1024) }
        f == "memory.current" && NF { o[g] = o[g] " current:" int($1 / 1048576) }
        f == "memory.stat" && /^(anon|file|shmem|kernel|slab|inactive_file) / { o[g] = o[g] " " $1 ":" int($2 / 1048576) }
        f == "memory.events" && NF { o[g] = o[g] " " $1 "=" $2 }
        f == "memory.pressure" && /^some/ { o[g] = o[g] " pressure=" $5 }
        END { for (g in o) print "memory " at " " g ":" o[g] }' | tee -a "$BLOG/memory.txt"
}
name_of() { xdotool getwindowname "$1"; }
named() { name_of "$1" | grep -q "$2"; }
size_of() { e2e_browser_windows | sed -n "s/^$1 [-0-9]* [-0-9]* //p"; }
sized() { [ "$(size_of "$1")" = "$2" ]; }

# both proxies up, one session waiting, nothing visible yet
get_ready() {
    wait_until 60 test -e "$BACKEND_LOG"
    proxy_start gvp-proxy-1; check proxy-1-starts $?
    proxy_start gvp-proxy-2; check proxy-2-starts $?
    wait_until "$GVP_READY" says "$BACKEND" 'session 1 ready'; check session-1-waits $? || return 1
    # what qubesd calls before it pauses a qube that was started in advance
    qrexec-client -d gvp-proxy-1 "DEFAULT:QUBESRPC qubes.WaitForRunningSystem dom0" < /dev/null; check proxy-says-it-runs $?
    [ "$(calls gvp.Display)" = 0 ]; check no-backend-while-waiting $? "$(calls gvp.Display) calls"
    [ "$(calls qtb.SocksMux)" = 0 ]; check no-tor-while-waiting $? "$(calls qtb.SocksMux) calls"
    [ -z "$(e2e_browser_windows)" ]; check no-window-while-waiting $?
    xl list | tee "$BLOG/xl-list-waiting.txt"
}

# no_browser NAME TEXT: one is wanted from the proxy NAME, and there is none.
# The proxy says why in the title of a small window; closing that ends it.
no_browser() {
    local w=""
    proxy_start "$1"; check "$1-starts" $?
    start_app "$1" &
    GUEST_NAME=$1 e2e_guid_start "$(xl domid "$1")"
    told() { w=$(e2e_list_windows 0 "\[FM\] Fata Morgana: $2" 600x90 | cut -d' ' -f1); [ -n "$w" ]; }
    wait_until 240 told "$1" "$2"; check "$1-says-why" $? "$2"
    e2e_shot "$1"
    [ -z "$w" ] || qtb-xprobe close -w "$w"
    wait_until 60 gone "$1"; check "$1-ends-with-its-window" $?
    wait_until 20 test -e "$BLOG/app-$1.code"
    [ "$(cat "$BLOG/app-$1.code")" = 1 ]; check "$1-call-fails" $? "$(cat "$BLOG/app-$1.code")"
    rm -f "$BLOG/app-$1.code"
}

# after the last window was closed
all_over() {
    wait_until "$GVP_WAIT" gone "$BACKEND"; check backend-ends-after-last-browser $?
    # A proxy that was in use ended with its browser, and so did the call in
    # it; the tests check that. One that was never used just goes on.
    for f in "$BLOG"/app-*.code; do
        [ "$(cat "$f")" = 0 ]; check "call-ends-well-$(basename "$f" .code)" $? "$(cat "$f")"
    done
    for p in gvp-proxy-1 gvp-proxy-2; do
        if ! gone "$p"; then e2e_result left-over "$p"; xl destroy "$p"; fi
    done
    [ -z "$(e2e_browser_windows)" ]; check no-window-left $?
    ! grep deny "$POLICY"; check nothing-refused $?
}

summary() {
    cp "$POLICY" "$BLOG/"
    e2e_result fails "$fails"
    [ "$fails" = 0 ]
}
