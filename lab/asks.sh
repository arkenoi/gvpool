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
U='systemctl --user -M ark@' ; W='qubes-widget@qui-devices' ; A=/home/ark/.local/share/icons ; I=$A/hicolor
look 1-start ; root "find $A/NsCDE -name 'qu*' | sort | head -30 ; ls -la $A/NsCDE/icon-theme.cache"
root "mv $I /tmp/hicolor-away ; $U restart $W" ; look 2-without-our-hicolor ; root "mv /tmp/hicolor-away $I"
root "mv $A/NsCDE /tmp/nscde-away ; $U restart $W" ; look 3-without-the-theme ; root "mv /tmp/nscde-away $A/NsCDE ; $U restart $W" ; look 4-both
xfce "bash /opt/q/cde-qubes43-dom0/install-dom0.sh -y" > "$O/install3.log" 2>&1 ; look 5-installed-again
echo "--- who makes the power manager ask"
cat > /tmp/asks.sh <<'P'
exec > /tmp/asks.txt 2>&1
n() { grep -c member=CheckAuthorization /tmp/mon.txt ; }
own() { for p in polkitd xfce4-power-man ; do i=$(pgrep -x $p | head -1) ; echo -n "$p $(awk '/^RssAnon/ {print $2}' /proc/$i/status) kB  " ; done ; echo ; }
dbus-monitor --system "member=CheckAuthorization" "type=signal,sender=org.freedesktop.login1" "type=signal,sender=org.freedesktop.PolicyKit1" > /tmp/mon.txt & sleep 8
case_() { local w=$1 a t=$(date '+%F %T') ; shift ; sleep 1 ; a=$(n) ; for i in $(seq $N) ; do "$@" > /dev/null 2>&1 ; done ; sleep 5 ; echo "$w, $N times: $(($(n)-a)) questions; in the journal: $(journalctl -q --since "$t" -o cat | grep -c 'New session') new sessions, $(journalctl -q --since "$t" -o cat | grep -c 'session opened for user ark') pam ark, $(journalctl -q --since "$t" -o cat | grep -c 'session opened for user root') pam root" ; }
grep -H systemd /etc/pam.d/{runuser,runuser-l,sudo,sudo-i,su,su-l,system-auth,systemd-user} ; rpm -q systemd sudo util-linux ; own
N=20 ; case_ "nothing" sleep .2
case_ "runuser -u ark from a service" runuser -u ark -- true
: > /tmp/mon.txt ; case_ "sudo -u ark from a service" sudo -u ark true ; echo "signals in that time:" ; grep '^signal' /tmp/mon.txt | sed 's/.*path=//;s/_[0-9a-f]*;/_N;/' | sort | uniq -c | sort -rn | head
sudo -u ark sh -c 'loginctl show-session $XDG_SESSION_ID -p Class -p Type -p Service -p Leader' ; loginctl list-sessions --no-pager
case_ "sudo from a service to root" sudo true
case_ "runuser -l ark from a service" runuser -l ark -c true
case_ "sudo to root inside the desktop" inside xfce4-session sudo true
case_ "systemctl --user -M ark@" systemctl --user -M ark@ is-active default.target
own ; N=300 ; case_ "sudo -u ark from a service" sudo -u ark true ; own
echo END
P
root 'cat > /tmp/asks.sh ; systemd-run -q --unit=asks bash /tmp/asks.sh' < /tmp/asks.sh
for i in $(seq 20) ; do sleep 15 ; root 'tail -1 /tmp/asks.txt' | grep -q '^END' && break ; done ; root 'cat /tmp/asks.txt'
vm off
