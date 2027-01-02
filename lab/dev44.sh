#!/bin/bash
# where are the 4.4 packages, and the devices widget in them
cd /tmp; for r in r4.4 r4.4/current-testing/dom0 r4.4/unstable/dom0 r4.4/current/dom0; do echo "== $r"; curl -sL "https://yum.qubes-os.org/$r/" | grep -o 'href="[^"]*"' | head -20; done
dnf -q -y install cpio diffutils 'dnf-command(download)' > /dev/null 2>&1
for b in current-testing current; do for fc in fc41 fc42 fc43 fc44; do printf '[q]\nname=q\nbaseurl=https://yum.qubes-os.org/r4.4/%s/dom0/%s\ngpgcheck=0\n' $b $fc > /etc/yum.repos.d/q.repo; echo "$b $fc"; dnf -q --refresh repoquery --repo q 'qubes-desktop-linux-manager*' 2>&1 | tail -3; done; done
