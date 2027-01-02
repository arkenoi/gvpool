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
U='systemctl --user -M ark@' ; W='qubes-widget@qui-devices' ; I=/home/ark/.local/share/icons/hicolor
look 1-start ; root "cat /usr/bin/widget-wrapper ; $U list-units 'qubes-widget*' --no-legend --plain ; ls -la $I /usr/share/icons/hicolor | head -40 ; find /home/ark/.local/share/icons -name 'icon-theme.cache' -o -name 'qubes-devices*'"
xfce 'xfconf-query -c xsettings -lv' | grep -i "icon\|theme\|scal\|dpi"
root "$U restart $W" ; look 2-widget-restarted
root "pkill -9 -u ark -f qui-devices" ; look 3-widget-killed ; root "$U status $W --no-pager | head -5"
for i in 1 2 3 ; do root "pkill -u ark -f scripts/cdepanel.py" ; xfce "setsid -f sh -c 'exec /home/ark/.themes/cdetheme/startpanel > /tmp/p.log 2>&1'" ; sleep 6 ; done ; look 4-panel-three-times
xfce "gtk-update-icon-cache -f -t $I" ; root "$U restart $W" ; look 5-user-cache
root "mv $I/icon-theme.cache /tmp/old.cache ; gtk-update-icon-cache -f /usr/share/icons/hicolor" ; look 6-system-cache-new ; root "$U restart $W" ; look 7-and-widget
root 'touch /usr/share/icons/hicolor' ; root "$U restart $W" ; look 8-system-cache-stale
xfce 'xfconf-query -c xsettings -p /Net/IconThemeName -s Adwaita' ; look 9-theme-changed ; xfce 'xfconf-query -c xsettings -p /Net/IconThemeName -s NsCDE' ; look a-theme-back
root "mv $I/22x22 /tmp/h22" ; root "$U restart $W" ; look b-without-22 ; root "mv /tmp/h22 $I/22x22"
root "mv $I /tmp/hicolor-away" ; root "$U restart $W" ; look c-without-ours ; root "mv /tmp/hicolor-away $I" ; look d-ours-again ; root "$U restart $W" ; look e-and-widget
vm off
