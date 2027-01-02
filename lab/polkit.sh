#!/bin/bash
# what Fedora 41's polkitd keeps of each question, under the rule of Qubes' dom0
dnf -q -y install polkit dbus-daemon python3-dbus procps-ng util-linux > /dev/null 2>&1; rpm -q polkit polkit-libs duktape glib2; rpm -q --changelog polkit | head -20
groupadd -f qubes; useradd -m -G qubes ark; mkdir -p /etc/polkit-1/rules.d
printf '%s\n' '//allow any action, detailed reporting without password prompt' 'polkit.addRule(function(action,subject) { if (subject.isInGroup("qubes")) return polkit.Result.YES; });' > /etc/polkit-1/rules.d/00-qubes-allow-all.rules; chmod -R a+rX /etc/polkit-1
mkdir -p /run/dbus; dbus-daemon --system --fork; /usr/lib/polkit-1/polkitd --no-debug > /tmp/p.log 2>&1 & sleep 3; pgrep -a polkitd; head -5 /tmp/p.log
runuser -u ark -- timeout 300 python3 /t/bench.py 20000 name process
runuser -u ark -- timeout 200 python3 /t/bench.py 4000 newnewconnection connectonly enumerate
