#!/bin/bash
# what Qubes' own app menu consists of, how it starts, who names it
cat > /etc/yum.repos.d/q.repo <<'R'
[q]
name=Qubes dom0
baseurl=https://yum.qubes-os.org/r4.3/current/dom0/fc41
gpgcheck=0
R
cd /tmp; mkdir x; dnf -q -y install cpio 'dnf-command(download)' > /dev/null 2>&1
dnf -q repoquery --repo q --whatrequires qubes-desktop-linux-menu | sed 's/^/requires it: /'
dnf -q download --repo q qubes-desktop-linux-menu qubes-desktop-linux-common qubes-desktop-linux-manager xfce4-settings-qubes qubes-manager qubes-gui-dom0 qubes-core-dom0 qubes-core-admin-client 2>&1 | tail -3; ls *.rpm
for f in *.rpm; do mkdir "x/$f"; (cd "x/$f"; rpm2cpio "../../$f" | cpio -idm --quiet 2>/dev/null); done; cd x
for f in */*.tar.gz; do tar -C "$(dirname "$f")" -xzf "$f"; done; rm -rf */*/qubes/tests */*/*/tests
echo "=== files"; for p in qubes-desktop-linux-menu xfce4-settings-qubes; do (cd "$(ls -d $p*noarch.rpm)"; find . -type f | grep -v "\.svg$\|locale\|\.pyc$\|\.png$" | head -60); done
echo "=== who names it"; grep -rIn "qubes-app-menu\|qubesos.appmenu\|open.qubes" . | grep -v "^./qubes-desktop-linux-menu.*\(README\|/doc/\|egg-info\)" | cut -c1-220 | head -70
grep -h Exec ./qubes-desktop-linux-menu*noarch.rpm/etc/xdg/autostart/*
echo "=== spec of the settings"; cat xfce4-settings-qubes*src.rpm/*.spec | sed -n '/^%install/,/^%changelog/p'
for f in $(find xfce4-settings-qubes*noarch.rpm -name '*.xml' -o -name 'xinitrc*' -o -path '*xfce4*rc'); do echo "--- $f"; grep -n "Super\|launcher\|menu\|popup" "$f" | head -40; done
echo "=== the program"; sed -n '/def do_activate/,$p' "$(ls qubes-desktop-linux-menu*noarch.rpm/usr/lib/python3*/site-packages/qubes_menu/appmenu.py)"
echo "=== polkit, dbus and sudo in Qubes' own programs"; grep -rIln "polkit\|PolicyKit\|pkexec\|systemctl\|libvirt.open\|login1" . | head -60
