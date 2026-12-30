#!/bin/bash
# mk-disk.sh IMAGE DISK: a disk with one partition as that of a Qubes template,
# ext4, with what is in IMAGE (erofs) or the directory IMAGE.
set -euo pipefail
[ $# = 2 ] || { sed -n '2,3s/^# //p' "$0"; exit 2; }
W=$(mktemp -d)
trap 'umount "$W" 2> /dev/null || true; rmdir "$W"' EXIT
from=$1
if [ -f "$1" ]; then mount -o loop,ro "$1" "$W"; from=$W; fi
mib=$(($(du -sm --apparent-size "$from" | cut -f1) * 11 / 10 + 200))
rm -f "$2"
truncate -s $((mib + 2))M "$2"
printf 'label: gpt\nstart=1MiB, size=%sMiB, name="Root filesystem"\n' "$mib" | sfdisk --quiet "$2"
mke2fs -q -t ext4 -d "$from" -E offset=1048576 "$2" "${mib}M"
