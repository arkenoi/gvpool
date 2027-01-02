#!/bin/bash
# extract.sh INSTALLER OUT: the service an installer writes
awk -v q="'" '/^cat > "\$SVC" <</{on=1; raw=index($0,q)>0; print raw?"RAW":"EXP" > "/dev/stderr"; next} on&&/^EOF$/{exit} on' "$1" > "$2"
