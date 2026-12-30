#!/bin/bash
# Records which system calls the sessions of a local test make, and compares
# them with backend/daemon/src/syscalls.txt:
#   sudo test/syscalls.sh TEST [ARGUMENT...]      a test of local.sh
# Run it with every new Tor Browser, X server or gvp-inner. A call that is
# missing from the list ends it with an error; one that no test needs is only
# named, since no test does everything. Without --write (first argument) the
# list stays as it is; with it the missing ones are added.
set -euo pipefail
. "$(dirname "${BASH_SOURCE[0]}")/bench/env.sh"
LIST=$TOP/backend/daemon/src/syscalls.txt
WRITE=0
if [ "${1-}" = --write ]; then WRITE=1; shift; fi
W=$(mktemp -d /tmp/gvp-calls.XXXXXX)
trap 'rm -rf "$W"' EXIT
chmod 755 "$W"
mkdir -m 1777 "$W/log"
# In place of runsc: the same with a record, and without the list, as calls
# that it refuses are not all recorded, and what follows them never.
cat > "$W/runsc" <<S
#!/usr/bin/python3 -I
import json, os, subprocess, sys
args = sys.argv[1:]
bundle = args[args.index("-bundle") + 1]
os.umask(0o077)
config = json.load(open(bundle + "/config.json"))
del config["linux"]["seccomp"]
os.makedirs(args[1] + "/bundle")
json.dump(config, open(args[1] + "/bundle/config.json", "w"))
args[args.index("-bundle") + 1] = args[1] + "/bundle"
# the session's files are all for reading only, but in a namespace of its own
subprocess.run(["mount", "--bind", "$W/log", "$W/log"], check=True)
subprocess.run(["mount", "-o", "remount,bind,rw", "$W/log"], check=True)
os.execv("$RUNSC_DIR/runsc", ["runsc", "--debug", "--strace", "--debug-log=$W/log/%ID%.%COMMAND%", *args])
S
chmod 755 "$W/runsc"
rc=0
RUNSC=$W/runsc "$TOP/test/local.sh" "$@" || rc=$?
# "I1230 10:06:31.729589       1 strace.go:593] [   4:   7] Xvfb E openat(..."
sed -nE 's/.*\] \[ *[0-9]+(\( *[0-9]+\))?: *[0-9]+(\( *[0-9]+\))?\] .* E ([a-z_0-9]+)\(.*/\3/p' "$W"/log/*boot* | sort -u > "$W/made"
[ -s "$W/made" ] || { echo "nothing was recorded" >&2; exit 1; }
missing=$(LC_ALL=C comm -13 <(LC_ALL=C sort "$LIST") <(LC_ALL=C sort "$W/made"))
echo "not made in this test: $(LC_ALL=C comm -23 <(LC_ALL=C sort "$LIST") <(LC_ALL=C sort "$W/made") | tr '\n' ' ')"
if [ -n "$missing" ]; then
    echo "missing from the list: $(echo "$missing" | tr '\n' ' ')"
    if [ "$WRITE" = 1 ]; then
        echo "$missing" | LC_ALL=C sort -o "$W/new" - "$LIST"
        cat "$W/new" > "$LIST"
    else
        rc=1
    fi
fi
exit $rc
