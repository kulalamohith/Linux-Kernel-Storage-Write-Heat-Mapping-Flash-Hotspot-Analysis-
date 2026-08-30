#!/bin/sh
# Device-side sanity check for the QCS605 camera.
#
# No python here: the image ships 3.5.3, which cannot even parse heatmap.py
# (f-strings are 3.6+), and there is no matplotlib. Pass/fail is decided in
# awk; copy the zones dump to the host for plots and skew statistics.
#
# Writes only to a temporary loop-backed file. The /data partition is read
# through the mapping but never written through it.
#
#   ./test-device.sh
#   SIZE_MB=512 ZONE_MB=4 ./test-device.sh
set -e

DIR=$(cd "$(dirname "$0")" && pwd)
KO=${KO:-$DIR/dm-heat.ko}
CTL=${CTL:-$DIR/heatctl}
IMG=${IMG:-/data/dmheat-test.img}
SIZE_MB=${SIZE_MB:-1024}
ZONE_MB=${ZONE_MB:-16}
P66=${P66:-/dev/mmcblk0p66}
NAME=heat0
DBG=/sys/kernel/debug/dm-heat/$NAME
LOOP=
FAIL=0

cleanup() {
    $CTL remove $NAME 2>/dev/null || true
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null || true
    rm -f "$IMG"
}
trap cleanup EXIT

say() { echo; echo "== $* =="; }

say "preflight"
[ -f "$KO" ] || { echo "no $KO - Phase B (cross build) not done yet"; exit 1; }
[ -x "$CTL" ] || { echo "no $CTL"; exit 1; }
grep -q device-mapper /proc/misc || { echo "no device-mapper in kernel"; exit 1; }
mount | grep -q "on /sys/kernel/debug " || mount -t debugfs none /sys/kernel/debug
lsmod | grep -q '^dm_heat' || insmod "$KO"
dmesg | tail -3
echo "free on /data: $(df -m /data | awk 'NR==2{print $4" MB"}')"

say "setup: ${SIZE_MB} MB loop file, ${ZONE_MB} MB zones"
rm -f "$IMG"
fallocate -l ${SIZE_MB}M "$IMG"
LOOP=$(losetup -f --show "$IMG")
echo "loop: $LOOP"
$CTL create $NAME "$LOOP" $ZONE_MB
dmesg | tail -1

say "test 1: sequential write, histogram must be exactly flat"
dd if=/dev/zero of=/dev/mapper/$NAME bs=1M count=$SIZE_MB oflag=direct 2>&1 | tail -1
$CTL status $NAME
if awk -v e=$((ZONE_MB * 2048)) -v n=$((SIZE_MB / ZONE_MB)) '
        /^#/ { next }
        { c++; if ($3 != e) { printf "  zone %s wr=%s want %s\n", $1, $3, e; bad++ } }
        END {
            printf "  zones written: %d (want %d), each %d sectors\n", c, n, e
            if (c != n) bad++
            exit (bad ? 1 : 0)
        }' $DBG/zones; then
    echo "  PASS flat"
else
    echo "  FAIL flat"; FAIL=1
fi

say "test 2: flush accounting"
echo 1 > $DBG/reset
dd if=/dev/zero of=/dev/mapper/$NAME bs=4k count=1 conv=fsync 2>/dev/null
FL=$(awk '/^# zone_mb/ { for (i = 1; i <= NF; i++) if ($i ~ /^flushes=/) { sub(/flushes=/, "", $i); print $i } }' $DBG/zones)
echo "  flushes=$FL"
[ "${FL:-0}" -gt 0 ] && echo "  PASS flush" || { echo "  FAIL flush"; FAIL=1; }

say "test 3: discard (this is the .iterate_devices check)"
echo 1 > $DBG/reset
if blkdiscard /dev/mapper/$NAME; then
    DI=$(awk '/^#/ { next } { s += $4 } END { print s + 0 }' $DBG/zones)
    echo "  discarded=$DI sectors (want $((SIZE_MB * 2048)))"
    [ "$DI" -eq $((SIZE_MB * 2048)) ] && echo "  PASS discard" \
        || { echo "  FAIL discard"; FAIL=1; }
else
    echo "  FAIL: blkdiscard rejected - QUEUE_FLAG_DISCARD not set on the mapping"
    cat /sys/block/$(basename "$(readlink -f /dev/mapper/$NAME)")/queue/discard_max_bytes
    FAIL=1
fi

say "test 4: read-only smoke test over the real $P66"
# /data stays mounted on the raw partition. A second read-only path to the
# same block device is harmless. NOTHING is written through this mapping.
$CTL remove $NAME
$CTL create $NAME "$P66" $ZONE_MB
dd if=/dev/mapper/$NAME of=/dev/null bs=1M count=200 2>&1 | tail -1
$CTL status $NAME
RD=$(awk '/^#/ { next } { s += $2 } END { print s + 0 }' $DBG/zones)
WR=$(awk '/^#/ { next } { s += $3 } END { print s + 0 }' $DBG/zones)
echo "  read=$RD sectors (want 409600), written=$WR (must be 0)"
[ "$RD" -eq 409600 ] && [ "$WR" -eq 0 ] && echo "  PASS p66 read" \
    || { echo "  FAIL p66 read"; FAIL=1; }
cp $DBG/zones /tmp/zones-p66-read.txt
echo "  dump: /tmp/zones-p66-read.txt"

say "result"
[ $FAIL -eq 0 ] && echo "ALL PASS - zone arithmetic, flush, discard and real-device paths good" \
                || echo "FAILURES above - do not proceed to the /data step"
exit $FAIL
