#!/bin/bash
# vm.sh VM-DIR CDE-QUBES CDE OUT: lean-desktop.sh in a machine with Qubes' own packages for dom0's desktop and real logins
set -u ; L="$(cd "$(dirname "$0")" && pwd)" ; D=$1 Q=$2 C=$3 O=$4 ; T0=$Q/dom0/kde/session/test ; mkdir -p "$O"
cp "$D/key" /tmp/vmkey ; chmod 600 /tmp/vmkey ; S=(-q -i /tmp/vmkey -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
root() { timeout ${T:-120} ssh "${S[@]}" -p 2222 root@127.0.0.1 "$@" ; }
bad=0 ; ok() { local what=$1 ; shift ; if "$@" > /dev/null ; then echo "ok  $what" ; else echo "BAD $what" ; bad=1 ; fi ; }
wait_for() { local end=$((SECONDS + $1)) ; while [ $SECONDS -lt $end ] ; do "${@:2}" >/dev/null 2>&1 && return 0 ; sleep 1 ; done ; echo "  waited $1 s for: ${*:2}" ; return 1 ; }
xfce() { root "inside xfce4-session $*" ; } ; vm() { python3 "$T0/vm.py" "$@" ; } ; shot() { vm shot "$O/$1.png" ; }
greeter() { root 'pgrep -x lightdm-gtk-gre && ! pgrep -u ark -x xfce4-session' ; }
login() { wait_for 60 greeter || return 1 ; sleep 6 ; vm type qubes ; vm key ret ; wait_for 60 root "pgrep -u ark -x xfce4-session" ; sleep 15 ; }
logout() { xfce 'xfce4-session-logout --logout' ; sleep 6 ; }
menu() { root 'pgrep -u ark -x qubes-app-menu' ; } ; nomenu() { ! menu ; } ; panel() { root 'pgrep -u ark -f scripts/cdepanel.py | head -1 | grep .' ; }
sums() { root 'cd /home/ark/.themes/cdetheme/scripts && sha256sum QubesMenu.py Drawer.py cdepanel.py PanelStrip.py | cut -c1-12 | tr "\n" " "' ; }
mkdir -p "$O/full"
look() { sleep 4 ; vm shot "$O/full/$1.png" ; convert "$O/full/$1.png" -crop 58x75+374+721 +repage -scale 400% "$O/t-$1.png" ; echo "$1: $(convert "$O/t-$1.png" -format '%#' info: | cut -c1-12)" ; }
vm start "$D" ; wait_for 120 root true || exit 1
printf '#!/bin/bash\np=$(pgrep -u ark -x "$1" | head -1) ; shift\nmapfile -d "" -t e < <(cat /proc/$p/environ) ; exec runuser -u ark -- env -i "${e[@]}" "$@"\n' | root 'cat > /usr/local/bin/inside ; chmod 755 /usr/local/bin/inside'
root 'cat > /usr/local/bin/qubesd.py ; systemctl restart qubesd-stand-in' < "$L/qubesd2.py"
root 'mkdir -p /opt/q && tar -C /opt/q -xzf - && chown -R ark /opt/q' < "$Q/dist/cde-qubes43-dom0.tar.gz"
login ; xfce "bash /opt/q/cde-qubes43-dom0/install-dom0.sh -y" > "$O/install.log" 2>&1 ; tail -3 "$O/install.log" ; logout ; login
mkdir -p /tmp/rpms ; docker run --rm -v /tmp/rpms:/r fedora:41 bash -c 'dnf -q -y download --resolve --destdir=/r scrot xwininfo xterm > /tmp/l 2>&1 || tail -5 /tmp/l ; chmod -R a+rX /r' ; ls /tmp/rpms | wc -l
tar -C /tmp/rpms -cf - . | root 'mkdir -p /tmp/r && tar -C /tmp/r -xf - && cd /tmp/r && l=() && for f in *.rpm ; do rpm -q "$(rpm -qp --qf "%{NAME}" "$f" 2>/dev/null)" > /dev/null || l+=("$f") ; done ; rpm -i --nodeps "${l[@]}" 2>&1 | grep -v NOKEY | tail -5 ; rpm -q scrot xwininfo xterm && for x in scrot xwininfo xterm ; do ldd /usr/bin/$x | grep "not found" ; done ; true' || exit 1
for v in old new ; do for n in 04 07 10 15 16 18 19 20 ; do
    f=$(ls "$PWD/$v-win/dom0/$n"-*.sh) ; mkdir -p "/tmp/s/$v" ; m=$(bash "$L/extract.sh" "$f" "/tmp/s/$v/$n" 2>&1)
    [ "$m" = EXP ] && { { echo 'cat <<EOF' ; cat "/tmp/s/$v/$n" ; echo EOF ; } > /tmp/g.sh ; env -i bash /tmp/g.sh > "/tmp/s/$v/$n" ; }
done ; done
sed -n "/^cat > \"\$GUARD\" <<'EOF'/,/^EOF/p" "$PWD/new-win/dom0/20-install-notify-log-service.sh" | sed '1d;$d' > /tmp/s/guard
tar -C /tmp/s -cf - . | root 'mkdir -p /opt/s && tar -C /opt/s -xf - && chmod -R a+rX /opt/s && install -D -m 755 /opt/s/guard /usr/local/libexec/win-idd-notify-guard'
cat > /tmp/case.sh <<'P'
exec > /tmp/case.txt 2>&1
printf '#!/bin/bash\n[ "$1" = tb ] && echo win-idd-testbed ; exit 0\n' > /usr/local/bin/qvm-tags
printf '#!/bin/bash\ncase "$*" in *--tags*) echo tb ;; *) echo tb ; echo other ;; esac\n' > /usr/local/bin/qvm-ls ; chmod 755 /usr/local/bin/qvm-*
U="inside xfce4-session" ; n() { grep -ac member=CheckAuthorization /tmp/mon.txt ; }
dbus-monitor --system "member=CheckAuthorization" > /tmp/mon.txt & sleep 3
$U xfconf-query -c xfce4-notifyd -p /notification-log -n -t bool -s true ; $U xfconf-query -c xfce4-notifyd -p /log-level -n -t string -s always ; pkill -u ark xfce4-screensav ; $U xset s off -dpms
for i in 1 2 3 4 ; do $U setsid -f xterm -T "window $i" -geometry 40x8+$((i*150))+$((i*90)) -e sleep 900 ; sleep 1 ; done ; sleep 3
k=0 ; for w in $($U xdotool search --onlyvisible --class xterm) ; do k=$((k+1)) ; [ $k = 4 ] && q=other || q=tb ; $U xprop -id $w -f _QUBES_VMNAME 8s -set _QUBES_VMNAME $q ; done ; echo "$k windows"
run() { # run VERSION SERVICE ARG USER OUT
    if [ "$4" = root ] ; then systemd-run --quiet --pipe --wait --collect -E QREXEC_SERVICE_ARGUMENT="$3" -E PATH="$PATH" bash "/opt/s/$1/$2" "$3" > "$5" 2> "$5.err" < /dev/null
    else systemd-run --quiet --pipe --wait --collect --uid=ark -E QREXEC_SERVICE_ARGUMENT="$3" -E PATH="$PATH" -E HOME=/home/ark bash "/opt/s/$1/$2" "$3" > "$5" 2> "$5.err" < /dev/null ; fi ; echo $? > "$5.rc" ; }
what() { # what a service gave, without what differs each time
    echo "ends with $(cat "$1.rc")" ; sed 's/([0-9]* s ago)//' "$1.err" | head -3 ; if tar -tf "$1" > /dev/null 2>&1 && [ -s "$1" ] ; then d=$(mktemp -d) ; tar -C $d -xf "$1" ; (cd $d ; for f in $(ls) ; do case $f in *.png) echo "$f $(identify -format '%wx%h %#' "$f" | cut -c1-24)" ;; *) sed "s/^/$f: /" "$f" ;; esac ; done) ; else sed 's/now_unix_us=[0-9]*//' "$1" ; fi ; }
for who in ark root ; do for s in "04 tb" "15 tb" "16 tb" "10 query" "10 500x300" "18 HELLO" "20 tb" "19 tb" "07 tb" "04 other" "16 other" ; do set -- $s
    case $1 in 19|07|20) $U notify-send -a "Qube: tb" -t 40000 "tb: hello" "text" ; sleep 4 ;; esac
    for v in old new ; do
        [ "$1 $2" = "10 500x300" ] && { run old 10 400x200 ark /tmp/x ; }
        sleep 1 ; a=$(n) ; t=$(date +%s%N) ; run $v $1 $2 $who /tmp/out.$v ; t=$((($(date +%s%N)-t)/1000000)) ; sleep 3 ; eval "q$v=$(($(n)-a)) ; t$v=$t" ; what /tmp/out.$v > /tmp/w.$v
    done ; case $1 in 19|07|20) sleep 32 ;; esac ; same=same ; cp /tmp/out.new /tmp/last.$1 ; cmp -s /tmp/w.old /tmp/w.new || same=DIFFERENT
    echo "$who $1 $2: $same, questions $qold -> $qnew, ms $told -> $tnew" ; [ $same = same ] && head -4 /tmp/w.new | cut -c1-150 | sed 's/^/      /' || { diff /tmp/w.old /tmp/w.new | cut -c1-170 | head -12 ; }
done ; done
echo END
P
root 'cat > /tmp/case.sh ; systemd-run -q --unit=cases bash /tmp/case.sh' < /tmp/case.sh
for i in $(seq 70) ; do sleep 10 ; root 'tail -1 /tmp/case.txt' | grep -q '^END' && break ; done ; root 'cat /tmp/case.txt ; journalctl -q -u cases --no-pager | tail -5' ; shot windows
vm off
