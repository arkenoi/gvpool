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
icons() { xfce "python3 -c \"
import Xlib.display as D
d=D.Display(); r=d.screen().root; n=[0]
a=d.intern_atom('_XEMBED_INFO')
def w(x,h=0):
    for c in x.query_tree().children:
        try:
            if c.get_full_property(a,0) is not None and h and c.get_attributes().map_state==2: n[0]+=1
            w(c,h+1)
        except Exception: pass
w(r); print(n[0])\"" ; }
state() { root 'cd /home/ark && find .config .local .themes -type f ! -path "*/cache/*" ! -name "*.log" ! -name "*.pyc" ! -path "*/xfconf/*" ! -path "*/recent*" -exec sha256sum {} + | sort -k2 ; find /etc/systemd /run/systemd/transient -type f -o -type l | sort' ; }

vm start "$D" ; wait_for 120 root true || { tail -60 /tmp/vm.console ; exit 1 ; }
printf '#!/bin/bash\np=$(pgrep -u ark -x "$1" | head -1) ; [ -n "$p" ] || { echo "$1 does not run" ; exit 99 ; } ; shift\nmapfile -d "" -t e < <(cat /proc/$p/environ) ; exec runuser -u ark -- env -i "${e[@]}" "$@"\n' | root 'cat > /usr/local/bin/inside ; chmod 755 /usr/local/bin/inside'
root 'cat > /usr/local/bin/qubesd.py ; systemctl restart qubesd-stand-in' < "$L/qubesd2.py"
# a qube that takes the answers
printf '#!/bin/bash\nmkdir -p /tmp/qube ; n=$(grep -o "/tmp/[a-z-]*.txt" <<< "$*") ; cat > "/tmp/qube/$(basename "$n")" ; chmod -R a+rwX /tmp/qube\n' | root 'cat > /usr/local/bin/qvm-run ; chmod 755 /usr/local/bin/qvm-run ; runuser -l ark -c "type qvm-run"'
root 'printf "%s\n" "polkit.addRule(function(action,subject) { if (subject.isInGroup(\"qubes\")) return polkit.Result.YES; });" > /etc/polkit-1/rules.d/00-qubes-allow-all.rules ; ls /etc/polkit-1/rules.d ; rpm -q polkit xfce4-power-manager qubes-desktop-linux-menu xfce4-session'
root 'mkdir -p /opt/q && tar -C /opt/q -xzf - && chown -R ark /opt/q' < "$Q/dist/cde-qubes43-dom0.tar.gz" ; root 'mkdir -p /home/ark/lq-trial ; cat > /home/ark/lq-trial/lean-desktop.sh ; chown -R ark /home/ark/lq-trial' < "$L/lean-desktop.sh"
ok "login to Xfce" login
xfce "bash /opt/q/cde-qubes43-dom0/install-dom0.sh -y" > "$O/install.log" 2>&1 ; ok "the CDE panel is installed" grep -q '^Done' "$O/install.log"
# the panel of 15 December, the one that has been running in dom0 for long
git -C "$C" archive e9a2075 scripts | root 'tar -C /home/ark/.themes/cdetheme -x ; chown -R ark /home/ark/.themes/cdetheme/scripts' ; logout
ok "login with the panel of December" login ; ok "Qubes' menu runs" menu ; ok "the panel runs" panel ; shot 1-before ; echo "icons in the tray: $(icons | tee "$O/icons1")" ; root 'systemctl --user -M ark@ status qubes-app-menu --no-pager | head -12 ; cat /run/qubesd-unknown | sort | uniq -c | head' ; S1=$(sums) ; state > "$O/state1"
xfce 'busctl --user get-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager Environment' | tr ' ' '\n' | sed 's/^"//;s/"$//' | sort > "$O/env1"
P1=$(panel)
echo "--- the script" ; xfce "env COUNT=900 EVERY=10 FRESH=45s bash /home/ark/lq-trial/lean-desktop.sh" ; ok "it says so" root 'tail -1 /home/ark/lq-trial/lean-desktop.txt | grep -x DONE' ; ok "the qube has the answer" root 'grep -x DONE /tmp/qube/lean-desktop.txt'
ok "Qubes' menu is gone" nomenu ; ok "another panel runs" eval '[ -n "$(panel)" ] && [ "$(panel)" != "$P1" ]' ; echo "$S1/ $(sums)" ; ok "its files are the corrected ones" eval '[ "$(sums)" != "$S1" ]' ; sleep 5 ; shot 2-after ; echo "icons in the tray: $(icons | tee "$O/icons2")" ; ok "the same icons" cmp "$O/icons1" "$O/icons2"
echo "--- again" ; xfce "env COUNT=900 EVERY=10 FRESH=45s bash /home/ark/lq-trial/lean-desktop.sh" ; ok "a second time is fine" root 'tail -1 /home/ark/lq-trial/lean-desktop.txt | grep -x DONE'
echo "--- polkitd's new start, with a question every half second for 70 s" ; root 'pgrep -x polkitd ; runuser -u ark -- bash -c "b=0 ; g=0 ; for i in \$(seq 140) ; do if pkcheck --action-id org.freedesktop.login1.suspend --process \$\$ ; then g=\$((g+1)) ; else b=\$((b+1)) ; fi ; sleep .5 ; done ; echo \"answered \$g, not \$b\"" ; pgrep -x polkitd ; journalctl -u polkit -n 12 --no-pager -o short' | tee "$O/polkit.txt" ; ok "every question was answered" grep -q 'answered 140, not 0' "$O/polkit.txt" ; ok "by more than one polkitd" eval '[ "$(grep -xE "[0-9]+" "$O/polkit.txt" | sort -u | wc -l)" = 2 ]'
sleep 11 ; root 'cat /tmp/qube/who-asks-polkit.txt' | tee "$O/who1" ; ok "the count has them" grep -q 'CheckAuthorization org.freedesktop.login1.suspend' "$O/who1"
echo "--- a new login" ; logout ; ok "login" login ; ok "no Qubes menu" nomenu ; ok "the panel runs" panel ; shot 3-login
xfce 'busctl --user get-property org.freedesktop.systemd1 /org/freedesktop/systemd1 org.freedesktop.systemd1.Manager Environment' | tr ' ' '\n' | sed 's/^"//;s/"$//' | sort > "$O/env2" ; echo "what systemd knows of the session, before and now:" ; diff <(cut -d= -f1 "$O/env1") <(cut -d= -f1 "$O/env2") && echo same
echo "--- our own Qubes menu, and Menu Settings, without it" ; xfce 'sh -c "python3 /home/ark/.themes/cdetheme/scripts/QubesMenu.py system > /tmp/ourmenu.log 2>&1 &"' ; sleep 5 ; shot 4-our-menu ; root 'cat /tmp/ourmenu.log | tail -5' ; ok "nothing started Qubes' menu" nomenu ; vm key esc ; root 'pkill -u ark -f scripts/QubesMenu.py'
xfce 'sh -c "qubes-appmenu-settings > /tmp/settings.log 2>&1 &"' ; sleep 6 ; shot 5-settings ; root 'pgrep -u ark -af appmenu-settings ; tail -5 /tmp/settings.log' ; root 'pkill -u ark -f appmenu-settings'
echo "--- its button" ; xfce "gdbus call --session --dest org.qubesos.appmenu --object-path /org/qubesos/appmenu --method org.freedesktop.Application.Activate '{}'" ; sleep 4 ; ok "the button starts it" menu ; xfce "gdbus call --session --dest org.qubesos.appmenu --object-path /org/qubesos/appmenu --method org.freedesktop.Application.Activate '{}'" ; sleep 2 ; shot 6-button ; root 'journalctl _UID=$(id -u ark) --user-unit qubes-app-menu -n 8 --no-pager -o cat ; sort /run/qubesd-unknown | uniq -c | head' ; vm key esc
echo "--- who asks polkitd, and what makes the power manager grow"
own() { root "for p in polkitd xfce4-power-man ; do i=\$(pgrep -x \$p | head -1) ; echo -n \"\$p \$(awk '/^RssAnon/ {print \$2}' /proc/\$i/status) kB  \" ; done ; echo" ; }
asked() { sleep 11 ; root 'head -2 /tmp/qube/who-asks-polkit.txt | tail -1 ; sed -n "3,12p" /tmp/qube/who-asks-polkit.txt' ; }
own ; for i in $(seq 60) ; do root true ; done ; echo "after 60 logins over ssh:" ; own ; asked
xfce 'bash -c "for i in \$(seq 100) ; do xset dpms force off ; sleep .1 ; xset dpms force on ; sleep .1 ; done"' ; echo "after the screen went off and on 100 times:" ; own ; asked
xfce 'bash -c "for i in \$(seq 100) ; do sudo true ; systemctl status lightdm > /dev/null ; done"' ; echo "after 100 x sudo and systemctl status:" ; own ; asked
echo "--- back" ; xfce "env bash /home/ark/lq-trial/lean-desktop.sh back" ; ok "it says so" root 'tail -1 /home/ark/lq-trial/lean-desktop.txt | grep -x DONE' ; ok "Qubes' menu runs" menu ; ok "the panel runs" panel ; ok "with its files from before" eval '[ "$(sums)" = "$S1" ]'
state > "$O/state2" ; echo "what differs from before:" ; diff "$O/state1" "$O/state2" ; logout ; ok "login" login ; ok "Qubes' menu starts with the desktop again" menu ; shot 7-back
vm off ; [ $bad = 0 ] && echo "LEAN PASS" ; exit $bad
