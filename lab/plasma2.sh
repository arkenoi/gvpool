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
export HOME_IN=/home/ark ; P=/home/ark/plasma ; n=0
plasma() { root "inside plasmashell $*" ; }
glogin() { wait_for 60 greeter2 || return 1 ; [ -z "$1" ] || root "busctl call org.freedesktop.Accounts /org/freedesktop/Accounts/User\$(id -u ark) org.freedesktop.Accounts.User SetXSession s $1 ; systemctl restart lightdm" ; sleep 6 ; wait_for 60 greeter2 ; vm type qubes ; vm key ret ; wait_for 60 root "pgrep -u ark -x $2" ; }
greeter2() { root 'pgrep -x lightdm-gtk-gre && ! pgrep -u ark -x "xfce4-session|kwin_wayland"' ; }
# the tray's pictures as Plasma has them
cat > /tmp/sni.py <<'P'
import hashlib
from gi.repository import Gio
from PIL import Image
b = Gio.bus_get_sync(Gio.BusType.SESSION); W = 'org.kde.StatusNotifierWatcher'
from gi.repository import GLib
g = lambda n, p, i, k: b.call_sync(n, p, 'org.freedesktop.DBus.Properties', 'Get', GLib.Variant('(ss)', (i, k)), None, 0, 5000, None).unpack()[0]
for it in sorted(g(W, '/StatusNotifierWatcher', W, 'RegisteredStatusNotifierItems')):
    n, _, p = it.partition('/'); I = 'org.kde.StatusNotifierItem'
    try:
        t = str(g(n, '/' + p, I, 'Id')); px = g(n, '/' + p, I, 'IconPixmap')
        if not px: print(' ', t, 'by name', g(n, '/' + p, I, 'IconName')); continue
        w, h, d = max(px, key=lambda x: x[0]); d = bytes(d)
        s = hashlib.sha256(d).hexdigest()[:8]; print('  %-14s %dx%d %s' % (t[:14], w, h, s))
        if 'dev' in t: Image.frombytes('RGBA', (int(w), int(h)), d, 'raw', 'RGBA').resize((128, 128), 0).convert('L').save('/tmp/sni-%s.png' % s)
    except Exception as e: print(' ', it, repr(e)[:100])
P
look() { sleep 3 ; echo "$1:" ; root 'chmod a+r /tmp/sni.py' ; plasma 'python3 /tmp/sni.py' ; }
vm start "$D" ; wait_for 120 root true || exit 1
printf '#!/bin/bash\np=$(pgrep -u ark -x "$1" | head -1) ; [ -n "$p" ] || { echo "no $1" ; exit 99 ; } ; shift\nmapfile -d "" -t e < <(cat /proc/$p/environ) ; exec runuser -u ark -- env -i "${e[@]}" "$@"\n' | root 'cat > /usr/local/bin/inside ; chmod 755 /usr/local/bin/inside'
root 'cat > /tmp/sni.py' < /tmp/sni.py ; root 'cat > /usr/local/bin/qubesd.py ; systemctl restart qubesd-stand-in' < "$L/qubesd2.py"
root 'mkdir -p /opt/q && tar -C /opt/q -xzf - && chown -R ark /opt/q' < "$Q/dist/cde-qubes43-dom0.tar.gz"
tar -C "$Q/dom0/kde/session" -cf - plasma-beside files | root "mkdir -p $P && tar -C $P -xf - && chown -R ark $P"
root 'rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-41-primary /etc/pki/rpm-gpg/RPM-GPG-KEY-qubes-4.3-primary'
printf 'Section "InputClass"\nIdentifier "k"\nMatchIsKeyboard "on"\nOption "XkbLayout" "us,ru"\nOption "XkbOptions" "grp:shifts_toggle"\nEndSection\n' | root 'cat > /etc/X11/xorg.conf.d/00-keyboard.conf ; systemctl restart lightdm'
glogin "" xfce4-session ; sleep 8 ; xfce "bash /opt/q/cde-qubes43-dom0/install-dom0.sh -y" > "$O/install.log" 2>&1 ; tail -2 "$O/install.log"
T=900 xfce "bash -c 'echo y | $P/plasma-beside install'" > "$O/install2.log" 2>&1 ; tail -3 "$O/install2.log"
cat > /tmp/asks.sh <<'P'
exec > /tmp/asks.txt 2>&1
n() { grep -c member=CheckAuthorization /tmp/mon.txt ; }
own() { for p in polkitd xfce4-power-man ; do i=$(pgrep -x $p | head -1) ; echo -n "$p $(awk '/^RssAnon/ {print $2}' /proc/$i/status) kB  " ; done ; echo ; }
dbus-monitor --system "member=CheckAuthorization" "type=signal,sender=org.freedesktop.login1" "type=signal,sender=org.freedesktop.PolicyKit1" > /tmp/mon.txt & sleep 8
case_() { local w=$1 a t=$(date '+%F %T') ; shift ; sleep 1 ; a=$(n) ; for i in $(seq $N) ; do "$@" > /dev/null 2>&1 ; done ; sleep 5 ; echo "$w, $N times: $(($(n)-a)) questions; in the journal: $(journalctl -q --since "$t" -o cat | grep -c 'New session') new sessions, $(journalctl -q --since "$t" -o cat | grep -c 'session opened for user ark') pam ark, $(journalctl -q --since "$t" -o cat | grep -c 'session opened for user root') pam root" ; }
grep -H systemd /etc/pam.d/{runuser,runuser-l,sudo,sudo-i,su,su-l,system-auth,systemd-user} ; rpm -q systemd sudo util-linux ; own
N=20 ; N=20
case_ "nothing" sleep .2
case_ "sudo -u ark from a service" sudo -u ark true
sudo -u ark env | sort > /tmp/env1
echo 'Defaults:root !pam_session' > /etc/sudoers.d/90-quiet ; chmod 440 /etc/sudoers.d/90-quiet ; visudo -c | tail -3
case_ "the same with the line for sudo" sudo -u ark true
case_ "sudo to root with the line" sudo true
sudo -u ark env | sort > /tmp/env2 ; echo "environment, before and with the line:" ; diff /tmp/env1 /tmp/env2
sudo -u ark id ; sudo -u ark env DISPLAY=:0 XAUTHORITY=/home/ark/.Xauthority xprop -root -notype _NET_SUPPORTED | cut -c1-60
runuser -u ark -- sudo -n id -u ; runuser -u ark -- sudo -n -u ark true ; echo "ark's own sudo: $?"
own ; N=300 ; case_ "sudo -u ark with the line" sudo -u ark true ; own
echo END
P
root 'cat > /tmp/asks.sh ; systemd-run -q --unit=asks bash /tmp/asks.sh' < /tmp/asks.sh
for i in $(seq 20) ; do sleep 10 ; root 'tail -1 /tmp/asks.txt' | grep -q '^END' && break ; done ; root 'cat /tmp/asks.txt'
xfce 'xfce4-session-logout --logout' ; sleep 6
U='systemctl --user -M ark@' ; W='qubes-widget@qui-devices' ; A=/home/ark/.local/share/icons
glogin plasma plasmashell ; sleep 25 ; look "first login"
plasma 'kwriteconfig6 --file kdeglobals --group Icons --key Theme NsCDE' ; plasma 'sed -i s/gtk-icon-theme-name=.*/gtk-icon-theme-name=NsCDE/ /home/ark/.config/gtk-3.0/settings.ini'
again() { plasma 'busctl --user call org.kde.Shutdown /Shutdown org.kde.Shutdown logout' ; sleep 5 ; glogin plasma plasmashell ; sleep 14 ; }
again ; look "login with the theme"
root "mv $A/hicolor /tmp/h-away" ; again ; look "login without our hicolor folder" ; root "$U restart $W" ; look "the widget anew, without it" ; root "mv /tmp/h-away $A/hicolor"
again ; look "login with both"
vm off
