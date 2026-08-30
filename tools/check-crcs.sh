#!/bin/sh
# Phase B gate: does a cross-built dm-heat.ko match the CRCs the camera's
# kernel actually exports?
#
# MODVERSIONS means insmod compares a CRC per imported symbol. Those CRCs
# are a hash of each symbol's type signature, so a mismatch means a struct
# or prototype differs - exactly the case where forcing the load corrupts
# memory silently. docs/device-crcs-4.9.160-perf.txt was harvested from the
# __versions sections of the vendor's own DLKMs on the unit, so it is
# ground truth for every symbol they happen to import.
#
# No vendor module uses device-mapper, so the dm_* CRCs are absent and
# cannot be checked here. module_layout is the one that matters most: it
# encodes struct module and the core layout. If that matches and the
# overlapping symbols match, the tree is very probably right.
#
#   ./check-crcs.sh ../kernel/dm-heat.ko
set -e

KO=${1:-../kernel/dm-heat.ko}
REF=${REF:-$(dirname "$0")/../docs/device-crcs-4.9.160-perf.txt}

[ -f "$KO" ]  || { echo "no such module: $KO"; exit 1; }
[ -f "$REF" ] || { echo "no reference set: $REF"; exit 1; }

DUMP=$(modprobe --dump-modversions "$KO" 2>/dev/null) || {
    echo "modprobe --dump-modversions failed on $KO"; exit 1; }
[ -n "$DUMP" ] || { echo "$KO has no __versions section - built without MODVERSIONS"; exit 1; }

match=0; miss=0; unknown=0
echo "$DUMP" | while read -r crc sym; do
    ref=$(awk -v s="$sym" '$2 == s { print $1; exit }' "$REF")
    if [ -z "$ref" ]; then
        printf "  ?  %-30s %s  (not pinned by any vendor module)\n" "$sym" "$crc"
    elif [ "$ref" = "$crc" ]; then
        printf "  ok %-30s %s\n" "$sym" "$crc"
    else
        printf "  !! %-30s ours=%s device=%s\n" "$sym" "$crc" "$ref"
    fi
done

echo
echo "counts:"
echo "$DUMP" | while read -r crc sym; do
    ref=$(awk -v s="$sym" '$2 == s { print $1; exit }' "$REF")
    if   [ -z "$ref" ];        then echo unknown
    elif [ "$ref" = "$crc" ];  then echo match
    else                            echo mismatch
    fi
done | sort | uniq -c

ML_OURS=$(echo "$DUMP" | awk '$2 == "module_layout" { print $1 }')
ML_DEV=$(awk '$2 == "module_layout" { print $1 }' "$REF")
echo
if [ "$ML_OURS" = "$ML_DEV" ]; then
    echo "module_layout MATCHES ($ML_DEV) - core structs agree, tree looks right"
else
    echo "module_layout DIFFERS: ours=$ML_OURS device=$ML_DEV"
    echo "This is the wrong tree. Do not force the load."
fi
