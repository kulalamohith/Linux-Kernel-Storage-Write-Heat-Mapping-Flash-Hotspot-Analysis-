#!/bin/sh
# M1 sanity check: sequential writes across the whole device must produce
# a flat histogram. If it isn't flat, the zone arithmetic is wrong.
#
#   ./test-loop.sh /data/heattest.img 8   # 8 GB backing file
set -e

IMG=${1:-/data/heattest.img}
SIZE_GB=${2:-8}
ZONE_MB=${3:-16}
NAME=heat0
MNT=/mnt/heat
LOOP=

cleanup() {
    umount $MNT 2>/dev/null || true
    ./heatctl remove $NAME 2>/dev/null || true
    [ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null || true
}
trap cleanup EXIT

echo "== setup =="
[ -f "$IMG" ] || fallocate -l ${SIZE_GB}G "$IMG"
LOOP=$(losetup -f --show "$IMG")
echo "backing loop: $LOOP"
insmod ../kernel/dm-heat.ko 2>/dev/null || echo "(already loaded)"
./heatctl create $NAME "$LOOP" $ZONE_MB

echo "== test 1: sequential write, expect flat =="
dd if=/dev/zero of=/dev/mapper/$NAME bs=1M count=$((SIZE_GB * 1024)) \
   oflag=direct 2>&1 | tail -1
./heatctl status $NAME
python3 ./heatmap.py $NAME --png flat.png --csv flat.csv

echo "== test 2: ext4 + many small files, expect journal spike =="
echo 1 > /sys/kernel/debug/dm-heat/$NAME/reset
mkfs.ext4 -q -F /dev/mapper/$NAME
mkdir -p $MNT && mount /dev/mapper/$NAME $MNT
i=0
while [ $i -lt 2000 ]; do
    dd if=/dev/urandom of=$MNT/f$i bs=4k count=8 2>/dev/null
    i=$((i + 1))
done
sync
umount $MNT
./heatctl status $NAME
python3 ./heatmap.py $NAME --png journal.png --csv journal.csv

echo "== test 3: discard, expect di == device size =="
# This is the .iterate_devices check: without that callback DM never sets
# QUEUE_FLAG_DISCARD on the mapped device and blkdiscard fails outright.
echo 1 > /sys/kernel/debug/dm-heat/$NAME/reset
if blkdiscard /dev/mapper/$NAME; then
    ./heatctl status $NAME
    echo "expect discarded == $((SIZE_GB * 1024 * 2048)) sectors"
else
    echo "!! blkdiscard failed - discard not advertised on the mapping"
    cat /sys/block/$(basename $(readlink -f /dev/mapper/$NAME))/queue/discard_max_bytes
fi

echo "== done: flat.png journal.png =="
