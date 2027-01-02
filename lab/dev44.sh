#!/bin/bash
# the devices widget of Qubes 4.4's testing packages against 4.3's
cd /tmp; dnf -q -y install cpio diffutils 'dnf-command(download)' > /dev/null 2>&1
for v in 4.3/current 4.4/current-testing; do n=${v%%/*}; printf '[q%s]\nname=q\nbaseurl=https://yum.qubes-os.org/r%s/dom0/fc41\ngpgcheck=0\n' "$n" "$v" > /etc/yum.repos.d/q$n.repo; done
for n in 4.3 4.4; do mkdir -p d$n x$n; (cd d$n; dnf -q download --repo q$n qubes-desktop-linux-manager qubes-artwork --arch noarch 2>&1 | tail -3; ls); (cd x$n; for f in ../d$n/*.rpm; do rpm2cpio $f | cpio -idm --quiet; done); done
for n in 4.3 4.4; do echo "=== icons $n"; (cd x$n; find . \( -name "*qubes-devices*" -o -name "qui-*" \) -path "*icons*" | sort); done
echo "=== diff"; diff -ru --exclude=__pycache__ --exclude="*.pyc" x4.3/usr/lib/python3.13/site-packages/qui x4.4/usr/lib/python3.13/site-packages/qui | head -300; diff -r x4.3/lib/systemd x4.4/lib/systemd 2>&1 | head; diff -r x4.3/usr/lib/systemd x4.4/usr/lib/systemd 2>&1 | head -20; diff -r x4.3/etc x4.4/etc | head -30; cat x4.4/etc/xdg/autostart/qui-devices.desktop
