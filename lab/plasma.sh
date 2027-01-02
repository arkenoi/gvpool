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
xfce 'xfce4-session-logout --logout' ; sleep 6
glogin plasma plasmashell ; sleep 25 ; root 'rpm -q gtk3 plasma-workspace ; for w in devices clipboard ; do systemctl --user -M ark@ status qubes-widget@qui-$w --no-pager | head -4 ; done ; cat /home/ark/.config/gtk-3.0/settings.ini' ; look "first login" ; shot plasma
plasma 'kwriteconfig6 --file kdeglobals --group Icons --key Theme NsCDE' ; plasma 'sed -i s/gtk-icon-theme-name=.*/gtk-icon-theme-name=NsCDE/ /home/ark/.config/gtk-3.0/settings.ini'
for i in 1 2 3 4 5 6 ; do plasma 'busctl --user call org.kde.Shutdown /Shutdown org.kde.Shutdown logout' ; sleep 5 ; glogin plasma plasmashell ; sleep 14 ; look "login $i" ; done
for s in 1.5 2 1 ; do plasma "kscreen-doctor output.1.scale.$s" > /dev/null ; sleep 5 ; look "scale $s" ; done
plasma 'pgrep -u ark -a "xsettingsd|kded6|xembedsniproxy"' ; root 'cat /home/ark/.config/xsettingsd/xsettingsd.conf | head -20'
for t in Breeze_Dark Adwaita NsCDE ; do plasma "sed -i s/gtk-icon-theme-name=.*/gtk-icon-theme-name=$t/ /home/ark/.config/gtk-3.0/settings.ini" ; plasma "sed -i 's,Net/IconThemeName.*,Net/IconThemeName \"$t\",' /home/ark/.config/xsettingsd/xsettingsd.conf" ; root 'pkill -HUP -u ark xsettingsd' ; look "icon theme $t" ; done
plasma 'bash -c "pkill -u ark xembedsniproxy ; sleep 3 ; systemctl --user restart plasma-xembedsniproxy"' ; look "the tray's helper anew"
root 'systemctl --user -M ark@ restart qubes-widget@qui-devices' ; look "the widget anew" ; root 'XDG=1 ; ls /tmp/sni-*'
for f in $(root 'ls /tmp/sni-*.png') ; do root "cat $f" > "$O/$(basename "$f")" ; done
vm off
