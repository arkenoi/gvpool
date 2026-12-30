# shellcheck shell=bash disable=SC2034
# For install.sh and uninstall.sh: names of everything they make in dom0.
BACKEND=gvp-backend
DVM=gvp-dvm
GUI=fata-morgana                    # disposable template: the one the user sees
TAG=gvp-proxy                       # its disposables have it from there
TOR=gvp-tor                         # disposable template of --own-tor
SHARED=core-tor-u                   # the one tor qube for all, made only if there is none
OWN_KERNEL=gvp-backend              # of --small-kernel
MARK=gvpool-managed                 # feature of the qubes made here
GUARDS=gvpool-guards                # feature of a tor qube whose guards gvpool-manager keeps
FILE_MARK=gvpool-managed-file       # in every file written here
DESTDIR=${GVP_DESTDIR:-}            # for tests
KERNELS=$DESTDIR/var/lib/qubes/vm-kernels
POLICY=$DESTDIR/etc/qubes/policy.d/30-gvpool.policy
# read after the user's own 30-user.policy, and before Qubes Global Config's 50-config-...
POLICY_LATE=$DESTDIR/etc/qubes/policy.d/31-gvpool.policy
BIN=$DESTDIR/usr/local/bin
AUTOSTART=$DESTDIR/etc/xdg/autostart/gvpool-manager.desktop
# of versions that had fixed proxy qubes and a menu entry of their own
OLD_FILES=("$BIN/gvpool-launch" "$DESTDIR/usr/local/share/applications/gvpool-tor-browser.desktop")

die() { echo "${0##*/}: $*" >&2; exit 1; }
run() { printf '  %s\n' "$*"; "$@"; }
exists() { qvm-check --quiet "$1" > /dev/null 2>&1; }
managed() { [ "$(qvm-features "$1" "$MARK" 2> /dev/null)" = 1 ]; }
old_proxies() { qvm-ls --raw-data --fields NAME | grep -E '^gvp-proxy-[0-9]+$' || true; }
# disposables TEMPLATE: those that exist now
disposables() { qvm-ls --raw-data --fields NAME,CLASS,TEMPLATE | awk -F'|' -v t="$1" -v b="$BACKEND" '$2 == "DispVM" && $3 == t && $1 != b { print $1 }'; }
# clients NAME: qubes that somebody has connected to the network through it
clients() { qvm-ls --raw-data --fields NAME,NETVM | awk -F'|' -v n="$1" '$2 == n { print $1 }'; }
klass() { qvm-ls --raw-data --fields NAME,CLASS | awk -F'|' -v n="$1" '$1 == n { print $2 }'; }

running() { qvm-check --quiet --running "$1" > /dev/null 2>&1; }
# stop_all: ends the manager, all browsers and what belongs to them.
stop_all() {
    local name
    if running "$BACKEND" && managed "$BACKEND" && [ "$YES" = 0 ]; then
        read -r -p "This closes all browsers of Fata Morgana. Go on? [y/N] " name || true
        [ "$name" = y ] || die "nothing changed"
    fi
    pkill -u "$(id -u)" -f '^/usr/bin/python3 /usr/local/bin/gvpool-manager' || true
    # otherwise Qubes puts a new one in the place of each that is killed
    if exists "$GUI" && managed "$GUI" && [ -n "$(qvm-features "$GUI" preload-dispvm-max 2> /dev/null)" ]; then
        run qvm-features --unset "$GUI" preload-dispvm-max
    fi
    for name in $(disposables "$GUI") "$BACKEND" $(disposables "$TOR") "$SHARED" $(old_proxies); do
        if [ "$name" = "$SHARED" ] && [ -n "$(clients "$name")" ]; then continue; fi
        # one can be gone by now: the last window took it along
        if managed "$name" && running "$name"; then run qvm-kill "$name" || true; fi
    done
    # Qubes itself removes disposables that were killed, a moment later. Until
    # then their templates can be neither removed nor made ordinary qubes.
    for ((name = 0; name < 20; name++)); do
        [ -n "$(disposables "$GUI")$(disposables "$TOR")" ] || break
        sleep 0.5
    done
}
# What a sandbox and a proxy rest on in dom0. Older ones have known holes that
# a qube could use.
NEEDED_XEN=4.19.6-10 NEEDED_GUI=4.3.21 NEEDED_KERNEL=6.18.53
# below VERSION NEEDED
below() { [ "$1" != "$2" ] && [ "$(printf '%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; }
# old_versions: a line for everything that needs an update
old_versions() {
    local have at boot
    if read -r have at < <(rpm -q --qf '%{VERSION}-%{RELEASE} %{INSTALLTIME}\n' xen-hypervisor 2> /dev/null); then
        boot=$(sed -n 's/^btime //p' /proc/stat)
        if below "$have" "$NEEDED_XEN"; then echo "Xen is $have: update dom0 to $NEEDED_XEN or later, and restart the computer"
        elif [ "$at" -gt "$boot" ]; then echo "Xen was updated, but the old one still runs: restart the computer"; fi
    else echo "the version of Xen could not be read; it should be $NEEDED_XEN or later"; fi
    if have=$(rpm -q --qf '%{VERSION}\n' qubes-gui-daemon 2> /dev/null); then
        ! below "$have" "$NEEDED_GUI" || echo "qubes-gui-daemon is $have: update dom0 to $NEEDED_GUI or later"
    else echo "the version of qubes-gui-daemon could not be read; it should be $NEEDED_GUI or later"; fi
    have=$(qvm-prefs "$BACKEND" kernel)
    if [ "$have" = "$OWN_KERNEL" ]; then have=$(cat "$KERNELS/$OWN_KERNEL/version"); fi
    if [[ $have =~ ^[0-9]+\.[0-9] ]]; then
        ! below "${have%%-*}" "$NEEDED_KERNEL" || echo "the kernel of $BACKEND is $have: update dom0's kernel-qubes-vm to $NEEDED_KERNEL or later, and make that the default kernel of the qubes"
    else echo "$BACKEND starts a kernel that is not from dom0 (${have:-its own}); it should be $NEEDED_KERNEL or later"; fi
}
# remove_tor NAME: if it was made here, and nothing else uses it
remove_tor() {
    if ! exists "$1" || ! managed "$1"; then return 0; fi
    if [ -n "$(clients "$1")" ]; then
        echo "  $1 stays, these qubes are connected to it:" $(clients "$1")
        return 0
    fi
    run qvm-remove --force "$1"
}
remove_old() {
    local f q
    for q in $(old_proxies); do
        if managed "$q"; then run qvm-remove --force "$q"; fi
    done
    for f in "${OLD_FILES[@]}"; do
        if [ -e "$f" ] && grep -q "$FILE_MARK" "$f"; then run sudo rm -f "$f"; fi
    done
}
