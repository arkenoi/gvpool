#!/bin/bash
# Sets gvpool up in dom0 of Qubes OS R4.3, or changes an existing setup.
#
#   ./install.sh --template NAME [options]
#
#   --template NAME    template in which backend/install.sh has been run
# where tor runs, at most one of
#   --shared-tor NETVM one tor qube for all browsers, core-tor-u, with the
#                      unikernel of qubes-mirage-tor, which keeps the browsers'
#                      circuits apart. If there is none, it is made here and
#                      connected to NETVM; one that is there stays as it is.
#                      This is what a first installation does without any of
#                      the three; NETVM is then the default netvm.
#   --own-tor NETVM    a qube with that unikernel for each browser: disposables
#   --tor NAME         a tor qube that is there already, with the service
#                      qtb.SocksMux: qtb's torvm part, or that unikernel
# options
#   --tor-guard ID     with --shared-tor and --own-tor: the only entry guard (40
#                      hex digits); otherwise tor picks one at random, and
#                      gvpool-manager keeps it for the next starts, 3 to 4 months
#   --keep-guards      with a core-tor-u that was there before: the same for that
#                      one, in its kernelopts. Its image must know --guards
#   --tor-control      with --tor: it answers control connections too (the
#                      unikernel does, qtb's part does not), so the browser
#                      shows its circuits. The other two imply it.
#   --sessions N       browsers that can exist at once, open and waiting [3]
#   --waiting N        of them kept ready and waiting [1]
#   --preload N        proxy qubes that Qubes keeps started in advance [1]
#   --session-mib M    memory limit of one browser, MiB [1200]
#   --proxy-mib M      memory of one proxy qube [64; more than 1920x1080: 128]
#   --small-kernel     start the backend with the kernel in this bundle instead of
#                      dom0's: a small part of it, with stricter checks. It is as
#                      new as the bundle; leave the option out to go back
#   --older            go back to a release older than the installed one
#   --yes              close browsers that are open without asking
#
# Run as the normal user; sudo is used for files outside of the home
# directory. It can be repeated: qubes are set to what is asked for, and
# everything runs with it after the next start of the qubes. It never touches
# a qube or file with one of its names that it has not made itself.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/lib.sh"
YES=0 TEMPLATE='' TORVM='' TOR_NET='' OWN_TOR=0 TOR_MODES=0 GUARD='' SESSIONS=3 WAITING=1 PRELOAD=1 SESSION_MIB=1200 PROXY_MIB='' TOR_CONTROL=0 KEEP_GUARDS=0 OLDER=0 SMALL=0 OPTIONS=()
while [ $# -gt 0 ]; do
    case $1 in
        --yes) YES=1; shift; continue ;;
        --older) OLDER=1; shift; continue ;;
        --small-kernel) SMALL=1 OPTIONS+=("$1"); shift; continue ;;
        --keep-guards) KEEP_GUARDS=1 OPTIONS+=("$1"); shift; continue ;;
        --tor-control) TOR_CONTROL=1 OPTIONS+=("$1"); shift; continue ;;
        --template) TEMPLATE=${2-} ;;
        --tor) TORVM=${2-}; TOR_MODES=$((TOR_MODES + 1)) ;;
        --shared-tor) TOR_NET=${2-}; TOR_MODES=$((TOR_MODES + 1)) ;;
        --own-tor) TOR_NET=${2-} OWN_TOR=1; TOR_MODES=$((TOR_MODES + 1)) ;;
        --tor-guard) GUARD=${2-} ;;
        --preload) PRELOAD=${2-} ;;
        --sessions) SESSIONS=${2-} ;;
        --waiting) WAITING=${2-} ;;
        --session-mib) SESSION_MIB=${2-} ;;
        --proxy-mib) PROXY_MIB=${2-} ;;
        *) sed -n '2,/^set /s/^# \{0,1\}//p' "$0"; [ "$1" = --help ] && exit 0; exit 2 ;;
    esac
    [ $# -ge 2 ] || die "$1 needs a value"
    [[ $2 != *[[:space:]]* ]] || die "not a name: $2"
    OPTIONS+=("$1" "$2")
    shift 2
done
for n in "$SESSIONS" "$WAITING" "$SESSION_MIB" "${PROXY_MIB:-64}"; do
    [[ $n =~ ^[1-9][0-9]{0,5}$ ]] || die "not a number: $n"
done
[ "$SESSIONS" -le 30 ] || die "more than 30 sessions are not supported"
[ "$WAITING" -le "$SESSIONS" ] || die "--waiting is larger than --sessions"
[[ $PRELOAD =~ ^[0-9]$ ]] || die "--preload is a number from 0 to 9"
[ -n "$TEMPLATE" ] || die "--template is needed (see --help)"
[ "$TOR_MODES" -le 1 ] || die "only one of --shared-tor, --own-tor and --tor is possible"
[ "$TOR_MODES" = 0 ] || [ -n "$TORVM$TOR_NET" ] || die "the name of a qube is missing (see --help)"
[ "$(id -u)" != 0 ] || [ -n "$DESTDIR" ] || die "run as the normal user, not as root"
command -v qvm-prefs > /dev/null || die "this is not dom0 of Qubes OS"
if [ "$TOR_MODES" = 0 ]; then
    # never another tor than before because an option was forgotten
    if exists "$BACKEND"; then die "say again which tor to use: --shared-tor, --own-tor or --tor (see --help)"; fi
    TOR_NET=$(qubes-prefs default_netvm)
    OPTIONS+=(--shared-tor "$TOR_NET")
fi
# MAKE_TOR: the tor qube or disposable template that is made or changed here
MAKE_TOR=''
if [ "$OWN_TOR" = 1 ]; then MAKE_TOR=$TOR
elif [ -z "$TORVM" ]; then
    if exists "$SHARED" && ! managed "$SHARED"; then
        [ -z "$GUARD" ] || die "$SHARED was not made by this script; name its guard there"
        TORVM=$SHARED TOR_NET=''
    else
        MAKE_TOR=$SHARED
        case $TOR_NET in '' | None) die "there is no default netvm: name the qube that tor reaches the network through, with --shared-tor" ;; esac
    fi
    TOR_CONTROL=1
fi
if [ -n "$MAKE_TOR" ]; then
    TOR_CONTROL=1
    [ -e "$HERE/vm-kernels/gvp-tor/vmlinuz" ] || die "this bundle was built without TOR_KERNEL and has no tor unikernel"
fi
if [ "$SMALL" = 1 ] && [ ! -e "$HERE/vm-kernels/$OWN_KERNEL/vmlinuz" ]; then die "this bundle was built without a kernel for the backend"; fi
if [ "$KEEP_GUARDS" = 1 ] && [ "$TORVM" != "$SHARED" ]; then die "--keep-guards is for a $SHARED that this script has not made"; fi
if [ -n "$GUARD" ]; then
    [ -n "$MAKE_TOR" ] || die "--tor-guard goes with --shared-tor and --own-tor"
    [[ $GUARD =~ ^[0-9A-F]{40}$ ]] || die "not the fingerprint of a guard: $GUARD"
fi
for q in "$TEMPLATE" "${TORVM:-$TOR_NET}"; do
    exists "$q" || die "there is no qube $q"
done
[ "$(klass "$TEMPLATE")" = TemplateVM ] || die "$TEMPLATE is no template"
for q in "$DVM" "$BACKEND" "$GUI" "$TOR"; do
    if exists "$q" && ! managed "$q"; then
        die "there is a qube $q that was not made by this script"
    fi
done
for f in "$POLICY" "$POLICY_LATE" "$BIN/gvpool-manager" "$BIN/gvpool-update" "$AUTOSTART"; do
    if [ -e "$f" ] && ! grep -q "$FILE_MARK" "$f"; then
        die "there is a file $f that was not made by this script"
    fi
done
(cd "$HERE" && sha256sum --quiet -c SHA256SUMS) || die "the bundle is damaged"
# number, browser, day it was built
RELEASE=''
if [ -e "$HERE/RELEASE" ]; then
    RELEASE=$(sed -n 's/^number //p; s/^browser //p; s/^built //p' "$HERE/RELEASE" | paste -sd ' ')
    read -r HAVE _ < <(qvm-features "$BACKEND" gvpool-release 2> /dev/null; echo) || true
    if [ "$OLDER" = 0 ] && [ "${RELEASE%% *}" -lt "${HAVE:-0}" ]; then
        die "a newer release is installed ($HAVE, this is ${RELEASE%% *}); with --older this one takes its place"
    fi
fi

# A proxy holds one picture as large as all screens together.
SCREEN=$(xrandr -q | sed -n 's/^Screen 0: .*current \([0-9]*\) x \([0-9]*\),.*/\1x\2/p')
if [ -z "$PROXY_MIB" ]; then
    PIXELS=${SCREEN/x/ * }
    PROXY_MIB=64
    if [ $((${PIXELS:-0})) -gt $((1920 * 1080)) ]; then PROXY_MIB=128; fi
fi
# gvpoold keeps 400 MiB for the rest of the qube, and starts a session only
# when it fits in what is left; the kernel takes its part before.
MAXMEM=$(((400 + SESSIONS * SESSION_MIB) * 103 / 100 + 100))
# It starts with what the waiting sessions need, each 600 MiB until it is used.
# gvpool-manager makes it larger (backend_mib there calculates the same), for
# which it needs sudo.
WAITING_MIB=$((SESSION_MIB < 600 ? SESSION_MIB : 600))
MEMORY=$((MAXMEM - SESSIONS * SESSION_MIB + WAITING * WAITING_MIB + 16))
if [ "$MEMORY" -ge "$MAXMEM" ] || ! sudo -kn true 2> /dev/null; then MEMORY=$MAXMEM MAXMEM=0; fi

# set VM PROPERTY VALUE
# A default is made explicit even where it is right: defaults follow others.
PREFS='' PREFS_OF=''
set_pref() {
    local want=$3
    case $2 in netvm | audiovm) want=${3:-None} ;; esac
    if [ "$PREFS_OF" != "$1" ]; then
        PREFS=$(qvm-prefs "$1")     # "name  D|-  value"
        PREFS_OF=$1
    fi
    if ! grep -qE "^$2 +- +$want *\$" <<< "$PREFS"; then
        run qvm-prefs -- "$1" "$2" "$3"      # a value can begin with --
    fi
}
# set_feature VM NAME VALUE
set_feature() {
    local have
    if ! have=$(qvm-features "$1" "$2" 2> /dev/null) || [ "$have" != "$3" ]; then
        run qvm-features "$1" "$2" "$3"
    fi
}
unset_feature() {
    if qvm-features "$1" "$2" > /dev/null 2>&1; then run qvm-features --unset "$1" "$2"; fi
}
# gvpool-manager writes down the guards of qubes that have this
keep_guards() {
    qvm-features "$1" "$GUARDS" > /dev/null 2>&1 || run qvm-features "$1" "$GUARDS" ''
}
# make CLASS NAME [option...]
make() {
    local class=$1 name=$2
    shift 2
    if ! exists "$name"; then
        run qvm-create --class "$class" "$@" --label red "$name"
        run qvm-features "$name" "$MARK" 1
    fi
}
# put FILE TARGET MODE
put() {
    if ! cmp -s "$1" "$2"; then
        run sudo install -D -m "$3" "$1" "$2"
    fi
}

# unikernel VM KERNEL MIB: settings of a qube that runs one
unikernel() {
    set_pref "$1" audiovm ''
    set_pref "$1" virt_mode pvh
    set_pref "$1" kernel "$2"
    set_pref "$1" maxmem 0
    set_pref "$1" memory "$3"
    set_pref "$1" vcpus 1
    set_pref "$1" include_in_backups False
    set_feature "$1" no-default-kernelopts 1
    set_feature "$1" no-monitor-layout 1
    set_feature "$1" skip-update 1
}

stop_all
remove_old

echo "Files"
put "$HERE/vm-kernels/gvp-proxy/vmlinuz" "$KERNELS/gvp-proxy/vmlinuz" 0644
if [ -n "$MAKE_TOR" ]; then
    put "$HERE/vm-kernels/gvp-tor/vmlinuz" "$KERNELS/gvp-tor/vmlinuz" 0644
fi
if [ "$SMALL" = 1 ]; then
    for f in vmlinuz version default-kernelopts-common.txt default-kernelopts-nopci.txt; do
        put "$HERE/vm-kernels/$OWN_KERNEL/$f" "$KERNELS/$OWN_KERNEL/$f" 0644
    done
fi
if [ "$OWN_TOR" = 1 ]; then
    TARGET=@dispvm:$TOR AGAIN=''
else
    # Asking again must not start a tor qube that was shut down on purpose.
    TARGET=${TORVM:-$SHARED} AGAIN=' autostart=no'
fi
WORK=$(mktemp)
trap 'rm -f "$WORK"' EXIT
sed "s/@TORVM@/$TARGET/; s/@AGAIN@/$AGAIN/" "$HERE/30-gvpool.policy.in" > "$WORK"
# the late file first: without it, the early one alone would leave the proxies what Qubes allows every qube
put "$HERE/31-gvpool.policy" "$POLICY_LATE" 0664
put "$WORK" "$POLICY" 0664
put "$HERE/gvpool-manager" "$BIN/gvpool-manager" 0755
put "$HERE/gvpool-update" "$BIN/gvpool-update" 0755

echo "Backend: $SESSIONS sessions of $SESSION_MIB MiB; from $MEMORY to $((MAXMEM ? MAXMEM : MEMORY)) MiB"
make AppVM "$DVM" --template "$TEMPLATE"
set_pref "$DVM" template "$TEMPLATE"
set_pref "$DVM" template_for_dispvms True
set_pref "$DVM" netvm ''
set_pref "$DVM" audiovm ''
set_feature "$DVM" internal 1           # not in the menu; its disposable neither
make DispVM "$BACKEND" --template "$DVM"
set_pref "$BACKEND" netvm ''
set_pref "$BACKEND" audiovm ''
set_pref "$BACKEND" memory "$MEMORY"
set_pref "$BACKEND" maxmem "$MAXMEM"
set_pref "$BACKEND" vcpus 4
if [ "$SMALL" = 1 ]; then set_pref "$BACKEND" kernel "$OWN_KERNEL"
elif [ "$(qvm-prefs "$BACKEND" kernel)" = "$OWN_KERNEL" ]; then run qvm-prefs --default "$BACKEND" kernel; fi
set_pref "$BACKEND" include_in_backups False
set_feature "$BACKEND" gui ''
set_feature "$BACKEND" internal 1
if [ -n "$SCREEN" ]; then set_feature "$BACKEND" vm-config.gvp-screen "$SCREEN"; fi
set_feature "$BACKEND" vm-config.gvp-pool "$WAITING"
set_feature "$BACKEND" vm-config.gvp-sessions "$SESSIONS"
set_feature "$BACKEND" vm-config.gvp-session-mib "$SESSION_MIB"
set_feature "$BACKEND" vm-config.gvp-waiting-mib "$WAITING_MIB"  # less than that is enough until one is used
set_feature "$BACKEND" vm-config.gvp-tor-control "$TOR_CONTROL"
# for gvpool-update, and for gvpool-manager, which looks at the age
set_feature "$BACKEND" gvpool-options "${OPTIONS[*]}"
if [ -n "$RELEASE" ]; then set_feature "$BACKEND" gvpool-release "$RELEASE"; else unset_feature "$BACKEND" gvpool-release; fi
for f in gvpool-urgent gvpool-anyway prohibit-start; do unset_feature "$BACKEND" "$f"; done

if [ -n "$MAKE_TOR" ]; then
    if [ "$OWN_TOR" = 1 ]; then echo "Tor: one disposable for each browser, 96 MiB, connected to $TOR_NET"
    else echo "Tor: $MAKE_TOR for all browsers, 96 MiB, connected to $TOR_NET"; fi
    make AppVM "$MAKE_TOR" --template "$TEMPLATE"
    set_pref "$MAKE_TOR" template "$TEMPLATE"
    unikernel "$MAKE_TOR" gvp-tor 96
    if [ -n "$GUARD" ]; then
        set_pref "$MAKE_TOR" kernelopts "--guard=$GUARD"
        unset_feature "$MAKE_TOR" "$GUARDS"
    else
        # those that were kept stay
        set_pref "$MAKE_TOR" kernelopts "$(qvm-prefs "$MAKE_TOR" kernelopts | grep -oE -- '^--guards=[0-9A-F,]+$' || true)"
        keep_guards "$MAKE_TOR"
    fi
    set_pref "$MAKE_TOR" netvm "$TOR_NET"
    set_feature "$MAKE_TOR" gui ''
    set_feature "$MAKE_TOR" internal 1
    qvm-tags "$MAKE_TOR" list "$TOR" > /dev/null 2>&1 || run qvm-tags "$MAKE_TOR" add "$TOR"
    if [ "$OWN_TOR" = 1 ]; then set_pref "$MAKE_TOR" template_for_dispvms True
    else
        set_pref "$MAKE_TOR" provides_network True      # it can be a netvm, too
        set_pref "$MAKE_TOR" autostart True             # ready before the first browser
    fi
    if running "$MAKE_TOR"; then echo "$MAKE_TOR is in use: restart it yourself, for changes to take effect"; fi
else
    echo "Tor: $TORVM, which stays as it is"
    if [ "$KEEP_GUARDS" = 1 ]; then keep_guards "$TORVM"; fi
    if [ "$TORVM" = "$SHARED" ]; then echo "  its image needs the service qtb.SocksMux, which release v0.2.0 of qubes-mirage-tor lacks"; fi
fi
for q in "$TOR" "$SHARED"; do
    if [ "$q" != "$MAKE_TOR" ] && [ "$q" != "$TORVM" ]; then remove_tor "$q"; fi
done

echo "$GUI: a disposable of $PROXY_MIB MiB for each window"
make AppVM "$GUI" --template "$TEMPLATE"
set_pref "$GUI" template "$TEMPLATE"
unikernel "$GUI" gvp-proxy "$PROXY_MIB"
set_pref "$GUI" kernelopts ''
set_pref "$GUI" netvm ''
set_feature "$GUI" gui 1
# without these two Qubes refuses preload-dispvm-max; the third is for later releases
set_feature "$GUI" qrexec 1
set_feature "$GUI" supported-rpc.qubes.WaitForRunningSystem 1
set_feature "$GUI" supported-rpc.qubes.WaitForSession 1
set_feature "$GUI" menu-items "tor-browser.desktop tor-browser-safer.desktop"
set_feature "$GUI" appmenus-dispvm 1
# the policy goes by the tag, and disposables get it from here
qvm-tags "$GUI" list "$TAG" > /dev/null 2>&1 || run qvm-tags "$GUI" add "$TAG"
set_pref "$GUI" template_for_dispvms True
MENU=$HOME/.local/share/qubes-appmenus/$TEMPLATE
if [ ! -e "$MENU/apps.templates/tor-browser.desktop" ] || [ ! -e "$MENU/apps.templates/tor-browser-safer.desktop" ] || [ ! -e "$MENU/apps.tempicons/tor-browser.png" ]; then
    # fetches the shortcuts and their icon from the template, which has to run for that
    running "$TEMPLATE" || run qvm-start "$TEMPLATE"
    run qvm-sync-appmenus "$TEMPLATE" || die "the shortcuts could not be fetched from $TEMPLATE; run this again when it starts"
    run qvm-appmenus --update --force "$GUI" || true
    run qvm-shutdown "$TEMPLATE" || true
fi
if [ "$PRELOAD" -gt 0 ]; then set_feature "$GUI" preload-dispvm-max "$PRELOAD"; fi

put "$HERE/gvpool-manager.desktop" "$AUTOSTART" 0644
echo "Done. In the menu there is now $GUI with two entries, Tor Browser and Tor Browser (Safer)."
if [ -n "$RELEASE" ] && ! qvm-features "$BACKEND" gvpool-from > /dev/null 2>&1; then
    echo "For updates with one command, say where you build: gvpool-update --from QUBE DIR"
fi
echo "gvpool-manager starts with your next login; to start it now:"
echo "  (systemd-cat -t gvpool-manager gvpool-manager &)"
OLD=$(old_versions)
if [ -n "$OLD" ]; then
    echo
    echo "NOT SAFE YET. This has known holes, which the browser's sandbox does not cover:"
    while read -r line; do echo "  * $line"; done <<< "$OLD"
fi
