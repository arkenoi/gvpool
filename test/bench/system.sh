#!/bin/bash
# system.sh: starts Debian's systemd with the backend's unit file on the kernel
# of build.sh, on emulated Xen, with disks as Qubes has them. The Qubes agents
# are not there; two small scripts stand in for what the unit asks of them.
# Needs $GVP_BUILD/dist, $GVP_BUILD/vmlinuz and debootstrap, and root.
set -euo pipefail
. "$(dirname "$0")/env.sh"
OUT=${1:-$GVP_BUILD/runs/system}
R=$GVP_BUILD/system-root
mkdir -p "$OUT"
rm -rf "${R:?}"
debootstrap --variant=minbase --include=systemd,systemd-sysv,udev,dbus,util-linux trixie "$R" http://deb.debian.org/debian > "$OUT/debootstrap.log"
rm -rf "$R"/var/cache/apt/archives/*.deb "$R"/var/lib/apt/lists/*
printf '/dev/mapper/dmroot / ext4 defaults,discard,noatime 1 1\n/dev/xvdc1 swap swap defaults 0 0\n' > "$R/etc/fstab"
echo gvp-backend > "$R/etc/hostname"
chroot "$R" groupadd --system qubes
printf '#!/bin/sh\ncase "$*" in *gvp-pool*) echo 1 ;; *gvp-screen*) echo 1920x1080 ;; *) exit 1 ;; esac\n' > "$R/usr/bin/qubesdb-read"
printf '#!/bin/sh\nexit 126\n' > "$R/usr/bin/qrexec-client-vm"
chmod 755 "$R"/usr/bin/{qubesdb-read,qrexec-client-vm}
echo 'SUBSYSTEM=="xen", MODE="0660"' > "$R/etc/udev/rules.d/99-qubes-test.rules"
printf 'SUBSYSTEM=="misc", KERNEL=="xen/*", GROUP="qubes", MODE="0660"\n' >> "$R/etc/udev/rules.d/99-qubes-test.rules"
mkdir -p "$R/usr/local/etc"
tar -C "$R/root" --no-same-owner -xzf "$GVP_BUILD/dist/gvpool-backend.tar.gz"
chroot "$R" sh /root/gvpool-backend/install.sh
rm -rf "$R/root/gvpool-backend"
# emulated, the browser takes minutes, as in the other tests here
mkdir -p "$R/etc/systemd/system/gvpool.service.d"
printf '[Service]\nExecStart=\nExecStart=/usr/lib/gvpool/gvpool-start --start-timeout 900\n' > "$R/etc/systemd/system/gvpool.service.d/emulated.conf"
cat > "$R/usr/local/bin/gvp-look" <<'L'
#!/bin/sh
# says what holds, on the console
say() { echo "@@ $*"; }
check() { n=$1; shift; if "$@" > /tmp/said 2>&1; then say "ok   $n"; else say "FAIL $n: $(head -c 300 /tmp/said | tr '\n' ' ')"; fi; }
i=0; until [ -d /sys/fs/cgroup/system.slice/gvpool.service/session-1 ] || [ $i = 300 ]; do sleep 1; i=$((i + 1)); done
i=0; until journalctl -u gvpool.service -o cat | grep -qE "session 1 ready|does not get ready" || [ $i = 500 ]; do sleep 2; i=$((i + 1)); done
check "gvpoold and a session run" sh -c 'systemctl is-active gvpool.service && journalctl -u gvpool.service -o cat | grep "session 1 ready"'
check "the system is a snapshot over the read-only disk" grep -q '^/dev/mapper/dmroot / ext4 rw' /proc/mounts
check "swap" grep -q xvdc1 /proc/swaps
check "a file can be written" sh -c 'echo x > /usr/x && sync && grep x /usr/x'
g=/sys/fs/cgroup/system.slice/gvpool.service/probe
mkdir $g
check "the disk opens" head -c 1 /dev/xvda
check "but not beside gvpoold" sh -c "echo \$\$ > $g/cgroup.procs; ! head -c 1 /dev/xvda"
check "no module can be loaded" sh -c '[ ! -e /proc/modules ]'
check "only the loopback device" sh -c '[ "$(ls /sys/class/net)" = lo ]'
check "nobody but root loads BPF" sh -c '[ "$(cat /proc/sys/kernel/unprivileged_bpf_disabled)" != 0 ]'
journalctl -u gvpool.service --no-pager -o cat | tail -n 25 | sed "s/^/@gvpoold /"
say "failed units: $(systemctl list-units --failed --plain --no-legend | cut -d' ' -f1 | tr '\n' ' ')"
say "started in: $(systemd-analyze 2>&1 | head -1)"
say "memory: $(grep -E 'MemTotal|MemAvailable' /proc/meminfo | tr -s ' \n' ' ')"
journalctl -b -p warning --no-pager -o cat | tail -n 40 | sed 's/^/@log /'
say end
systemctl poweroff
L
chmod 755 "$R/usr/local/bin/gvp-look"
printf '[Unit]\nAfter=gvpool.service\n[Service]\nExecStart=/usr/local/bin/gvp-look\nStandardOutput=tty\nTTYPath=/dev/hvc0\n[Install]\nWantedBy=multi-user.target\n' > "$R/etc/systemd/system/gvp-look.service"
chroot "$R" systemctl enable gvp-look.service 2> /dev/null
"$HERE/mk-disk.sh" "$R" "$GVP_BUILD/system.disk"
printf 'GVP_VOLATILE=1\n' > "$OUT/gvp.env"
sed -n '/^if \[ -n "\$GVP_VOLATILE"/,$p' "$HERE/pre.sh" > "$OUT/pre.sh"
sed -i '1i . /bench/gvp.env' "$OUT/pre.sh"
echo 'n=0; until grep -q "@@ end" /var/log/xen/console/guest-gvp-backend.log 2> /dev/null || grep -rq "@@ end" "$BLOG" || [ $n = 1000 ]; do sleep 2; n=$((n + 1)); done; [ $n != 1000 ]' > "$OUT/test.sh"
export QEMU_EXTRA="-m 4400M ${QEMU_EXTRA:-}"
"$QTB/test/xen-harness/run.sh" guest --no-qubes --kernel "$GVP_BUILD/vmlinuz" --disk "$GVP_BUILD/system.disk" \
    --cmdline "$(sed -n 's/^ *echo "\(root=[^"]*\) ".*/\1/p' "$TOP/build.sh")" --type pvh --mem 2000 --vcpus 2 --name gvp-backend \
    --pre "$OUT/pre.sh" --test "$OUT/test.sh" --file "$OUT/gvp.env:/bench/gvp.env" --out "$OUT" --timeout 2400 --quiet > "$OUT/host.log" 2>&1 || true
sed -n 's/^.*@@ //p' "$OUT/guest-console.log" | tr -d '\r'
grep -q '@@ end' "$OUT/guest-console.log" && ! grep -q '@@ FAIL' "$OUT/guest-console.log"
