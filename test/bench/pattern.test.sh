# shellcheck shell=dash
# Runs in dom0 when the backend qube is up. In place of the browser, sessions
# run qtb-pattern, whose picture is known: dom0 compares what its screen shows
# with it. The picture counts key and button presses.
. /bench/gvp-lib.sh
# pattern WINDOW KEYS,BUTTONS: the right picture within 60 s?
pattern() { wait_until 60 qtb-xprobe pattern -w "$1" "$2" > "$BLOG/pattern-last.txt" 2>&1; }

get_ready
# What gvpool-manager does. It starts with 850 MiB, enough for one session
# that waits; 1800 are enough for both in use.
mib() { xl list "$BACKEND" | awk 'END { print $3 }'; }
size_is() { [ "$(mib)" -le $(($1 + 5)) ] && [ "$(mib)" -ge $(($1 - 25)) ]; }
high() { qrun root "cat /sys/fs/cgroup/gvpool/session-$1/memory.high" < /dev/null 2> /dev/null; }
size_is 850; check starts-small $? "$(mib) MiB"
hand_out gvp-proxy-1; check window-1 $?
w1=$window
[ -n "$w1" ] || return 1
e2e_result size.1 "$(size_of "$w1")"
pattern "$w1" 0,0; check picture-1 $? "$(tail -1 "$BLOG/pattern-last.txt")"
e2e_shot first
sleep 3
[ "$(high 1)" = $((300 << 20)) ]; check less-memory-until-there-is-more $? "$(high 1)"
says "$BACKEND" 'waiting for memory for session 2'; check session-2-waits-for-memory $?
set_mib 1800
wait_until 300 size_is 1800; check memory-comes $? "$(mib) MiB"
lifted() { [ "$(high 1)" = max ]; }
wait_until 60 lifted; check whole-limit-now $? "$(high 1)"
wait_until "$GVP_WAIT" says "$BACKEND" 'session 2 ready'; check session-2-after-all $?
set_mib 1600; wait_until 300 size_is 1600; check memory-goes-back $? "$(mib) MiB"
set_mib 1800; wait_until 300 size_is 1800; check memory-comes-again $? "$(mib) MiB"
[ "$(calls qtb.SocksMux)" = 1 ]; check tor-after-handout $? "$(calls qtb.SocksMux) calls"

fetched() { grep -q "GET /ok-\|GET /failed-" "$BLOG/socks.log"; }
wait_until 120 fetched; grep -q "GET /ok-9[0-9]*" "$BLOG/socks.log"
check pages-through-tor $? "$(grep "GET /ok-\|GET /failed-" "$BLOG/socks.log" | cut -d' ' -f 3-)"

xdotool windowactivate --sync "$w1"; sleep 1
e2e_key a; pattern "$w1" 1,0; check key $? "$(tail -1 "$BLOG/pattern-last.txt")"
# shellcheck disable=SC2046
set -- $(e2e_browser_windows | grep "^$w1 ")
e2e_click $(($2 + $4 / 2)) $(($3 + $5 / 2)); pattern "$w1" 1,1; check click $? "$(tail -1 "$BLOG/pattern-last.txt")"

for size in "1100 700" "1500 950" "1203 801"; do
    # shellcheck disable=SC2086
    xdotool windowsize "$w1" $size
    wait_until 60 sized "$w1" "$size" && pattern "$w1" 1,1
    check "resize-$(echo "$size" | tr ' ' x)" $? "$(size_of "$w1"); $(tail -1 "$BLOG/pattern-last.txt")"
done
e2e_shot resized

# a second one beside it, while the first is in use
wait_until "$GVP_WAIT" says "$BACKEND" 'session 2 ready'; check session-2-waits $?
[ "$(calls qtb.SocksMux)" = 1 ]; check no-tor-for-session-2 $?
# qvm-copy: not before there is a browser
copy_in() { python3 -I /bench/copy-in.py "$@" > "$BLOG/copy-in.txt" 2>&1; }
copy_in gvp-proxy-2 early 10; grep -q refused "$BLOG/copy-in.txt"; check no-file-without-browser $? "$(cat "$BLOG/copy-in.txt")"
hand_out gvp-proxy-2; check window-2 $?
w2=$window
pattern "$w2" 0,0; check picture-2 $? "$(tail -1 "$BLOG/pattern-last.txt")"
xdotool windowactivate --sync "$w2"; sleep 1
e2e_key b; e2e_key b; pattern "$w2" 2,0; check keys-go-to-the-second $? "$(tail -1 "$BLOG/pattern-last.txt")"
xdotool windowactivate --sync "$w1"; sleep 1
pattern "$w1" 1,1; check first-got-none $? "$(tail -1 "$BLOG/pattern-last.txt")"
e2e_shot two
no_browser gvp-proxy-3 'all browsers are in use, or memory is short'

# Nothing in a sandbox is root in the backend qube, or the user of another
# sandbox. (runsc itself, outside, waits for the end.)
# shellcheck disable=SC2016
qrun root 'for s in 1 2; do for p in $(cat /sys/fs/cgroup/gvpool/session-$s/cgroup.procs); do
    echo "$s $(cat /proc/$p/comm) $(awk "/^Uid/ { print \$2 }" /proc/$p/status)"; done; done | sort | uniq -c' < /dev/null > "$BLOG/users.txt" 2>&1
awk '$3 != "runsc" { n[$2]++; if ($4 < 1048576 || ($4 in of && of[$4] != $2)) bad = 1; of[$4] = $2 }
    END { exit bad || !n[1] || !n[2] }' "$BLOG/users.txt"; check own-users-per-sandbox $?

# The qube's OOM killer takes a browser before anything else, and never gvpoold.
# shellcheck disable=SC2016
qrun root 'cd /sys/fs/cgroup/gvpool; for g in daemon session-1 session-2; do
    echo $g $(for p in $(cat $g/cgroup.procs); do cat /proc/$p/oom_score_adj; done | sort -u); done' < /dev/null > "$BLOG/oom.txt" 2>&1
[ "$(cat "$BLOG/oom.txt")" = "$(printf 'daemon -900\nsession-1 0\nsession-2 0')" ]; check oom-score $? "$(tr '\n' ' ' < "$BLOG/oom.txt")"

# dom0's GUI daemon is restarted: the window comes back with its picture
id=$(xl domid gvp-proxy-1)
GUEST_NAME=gvp-proxy-1 e2e_guid_stop "$id"; check guid-stops $?
hand_out gvp-proxy-1; check window-1-again $?
w1=$window
pattern "$w1" 1,1; check picture-1-again $? "$(tail -1 "$BLOG/pattern-last.txt")"
[ "$(calls qtb.SocksMux)" = 2 ]; check no-new-tor-connection $? "$(calls qtb.SocksMux) calls"

# A program in the second session takes memory until its limit ends the
# session, with its window and its proxy, and nothing else.
qrun root 'cat /sys/fs/cgroup/gvpool/session-*/memory.max /sys/fs/cgroup/gvpool/session-*/memory.current' < /dev/null > "$BLOG/memory.txt" 2>&1
touch "$BLOG/socks.log.eat"
wait_until 180 gone gvp-proxy-2; check memory-hog-ends-with-its-proxy $?
qrun root 'dmesg | grep -i "oom\|killed process"; free -m' < /dev/null > "$BLOG/memory-hog.txt" 2>&1
grep -q 'constraint=CONSTRAINT_MEMCG.*session-2' "$BLOG/memory-hog.txt"; check memory-limit-did-it $?
says "$BACKEND" 'session 2 over' && ! says "$BACKEND" 'session 1 over'; check only-that-session $?
xdotool windowactivate --sync "$w1"; sleep 1
e2e_key c; pattern "$w1" 2,1; check the-other-goes-on $? "$(tail -1 "$BLOG/pattern-last.txt")"

# The tor qube ends the call: the session gets a new one.
again() { grep -q "GET /again" "$BLOG/socks.log"; }
! again && [ "$(calls qtb.SocksMux)" = 2 ]; check one-call-per-browser $? "$(calls qtb.SocksMux) calls"
ended=0
for p in /proc/[0-9]*; do
    case $(tr '\0' ' ' 2>/dev/null < "$p/cmdline") in *qtb-muxd*) kill "${p#/proc/}" && ended=$((ended + 1)) ;; esac
done
[ "$ended" = 1 ]; check call-ended $? "$ended"
wait_until 120 again; check tor-comes-back $?
[ "$(calls "qtb.SocksMux+again")" -ge 1 ]; check asked-as-a-later-call $? "$(calls qtb.SocksMux) calls"
wait_until 30 named "$w1" "^\(\[.*\] \)\?Tor Browser"; check title-as-before $? "$(name_of "$w1")"

# Last, because the strip that names the file lies on the picture.
copy_in gvp-proxy-1 report.bin 1000003; check file-comes-in $? "$(cat "$BLOG/copy-in.txt")"
copy_in gvp-proxy-1 report.bin 5; [ "$(cat "$BLOG/copy-in.txt")" = 17 ]; check file-is-not-replaced $? "$(cat "$BLOG/copy-in.txt")"
sleep 2; e2e_shot file

# It is in the downloads now, and goes out: "Send to qube..." is in one of the
# two lines of the strip. The other qube breaks off the first time.
printf '#!/bin/sh\nexec python3 -I /bench/copy-out.py\n' > /etc/qubes-rpc/qubes.Filecopy
chmod 0755 /etc/qubes-rpc/qubes.Filecopy
copy_out() {
    local up n
    for up in 13 39; do
        # shellcheck disable=SC2046
        set -- $(e2e_browser_windows | grep "^$w1 ")
        n=$(calls qubes.Filecopy)
        e2e_click $(($2 + $4 - 125)) $(($3 + $5 - up))
        asked() { [ "$(calls qubes.Filecopy)" -gt "$n" ]; }
        wait_until 15 asked && return
    done
    return 1
}
copy_out; check file-is-offered $? "$(calls qubes.Filecopy) calls"
sleep 5; e2e_shot file-not-sent
for i in 1 2 3 4 5 6 7 8; do
    for p in $(pgrep -f '^python3 -I /bench/copy-out'); do echo "FILEOUT $(cut -d' ' -f1 /proc/uptime) $(sed -n 1p "/proc/$p/io")"; done
    sleep 5
done
[ -e /run/bench/copy-out.first ] && [ -n "$(size_of "$w1")" ]; check window-outlives-a-broken-copy $?
copy_out; check file-is-offered-again $? "$(calls qubes.Filecopy) calls"
sent() { [ -s /run/bench/copy-out.txt ]; }
wait_until 60 sent
want=$(python3 -I -c 'import random, zlib; print(zlib.crc32(random.Random(1000003).randbytes(1000003)))')
[ "$(cat /run/bench/copy-out.txt)" = "report.bin 1000003 $want True" ]; check file-goes-out $? "$(cat /run/bench/copy-out.txt)"
sleep 3; e2e_shot file-sent
tail -15 "$(console gvp-proxy-1)" | sed 's/^/FILEOUT /'

qtb-xprobe close -w "$w1"
wait_until "$GVP_WAIT" gone gvp-proxy-1; check proxy-1-ends-with-browser $?
all_over
no_browser gvp-proxy-4 'the backend does not answer'
summary
