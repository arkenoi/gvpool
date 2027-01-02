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
dnf -q download --repo q qubes-desktop-linux-menu qubes-desktop-linux-common qubes-desktop-linux-manager xfce4-settings-qubes qubes-manager qubes-gui-dom0 qubes-core-dom0 qubes-core-admin-client qubes-artwork polkit 2>&1 | tail -3; dnf -q download polkit polkit-libs xfce4-power-manager 2>&1 | tail -2; ls *.rpm
for f in *.rpm; do mkdir "x/$f"; (cd "x/$f"; rpm2cpio "../../$f" | cpio -idm --quiet 2>/dev/null); done; cd x
echo "=== files of the menu"; (cd qubes-desktop-linux-menu*; find . -type f | grep -v "\.svg$\|locale\|\.pyc$" | head -80)
echo "=== who names it"; grep -rIn "qubes-app-menu\|qubes_menu\|open.qubes\|appmenu.desktop" . 2>/dev/null | grep -v "^./qubes-desktop-linux-menu.*\(README\|/doc/\|\.pyc\)" | cut -c1-260 | head -80
for f in $(find . -path '*autostart*menu*' -o -name '*open-qubes*' -o -name '*menu*.desktop' -o -name '*menu*.service' | sort -u | head -12); do echo "--- $f"; cat "$f"; done
echo "=== the program"; cat $(find . -name 'appmenu.py' | head -1) | head -700
echo "=== polkit rules"; for f in $(find . -path '*polkit*' -name '*.rules'); do echo "--- $f"; cat "$f"; done
