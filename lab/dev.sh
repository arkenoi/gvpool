#!/bin/bash
# how Qubes' devices widget gets its icon
cat > /etc/yum.repos.d/q.repo <<'R'
[q]
name=Qubes dom0
baseurl=https://yum.qubes-os.org/r4.3/current/dom0/fc41
gpgcheck=0
R
cd /tmp; mkdir x; dnf -q -y install cpio file 'dnf-command(download)' > /dev/null 2>&1; dnf -q download --repo q qubes-desktop-linux-manager qubes-artwork --arch noarch 2>&1 | tail -3; for f in *.noarch.rpm; do (cd x; rpm2cpio "../$f" | cpio -idm --quiet); done; cd x
echo "=== icons"; find . | grep -i "devices\|qui-" | grep -v "\.py" | head -60
echo "=== names"; grep -rn "set_from_icon_name\|set_icon\|icon_name\|StatusIcon\|set_from_gicon\|IconTheme\|qubes-devices" ./usr/lib/python3*/site-packages/qui | grep -v "glade:" | cut -c1-200 | head -60
echo "=== tray"; cat ./usr/lib/python3*/site-packages/qui/devices/device_widget.py
echo "=== unit"; cat $(find . -name "qubes-widget*")
echo "=== short"; find . \( -name "*qubes-devices*" -o -name "qui-*" \) ! -path "*python*" ! -path "*.service" | sort; for f in $(find . -name "qubes-devices*.svg" | head -3); do head -c 600 "$f"; echo; done
