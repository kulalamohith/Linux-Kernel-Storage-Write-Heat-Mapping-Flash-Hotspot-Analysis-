#!/bin/sh
# Real write distribution from the camera WITHOUT the dm-heat module.
#
# block_bio_queue fires at the same point dm-heat counts: after
# blk_partition_remap (so sectors are absolute disk sectors) and before the
# request queue merges anything. So this measures the same thing dm-heat
# does, by a completely independent route - which makes it both a way to
# get data today and the cross-check for dm-heat later.
#
# Output is byte-compatible with /sys/kernel/debug/dm-heat/<name>/zones, so
#   tools/heatmap.py heat0 --input <this output>
# works unchanged on the host.
#
# Reads the static trace snapshot in short windows rather than streaming
# trace_pipe: cat's stdout is block-buffered into a pipe, so a killed
# stream silently loses its tail.
#
#   ./trace-heat.sh 300              # 5 minutes, 16 MB zones
#   DURATION=600 ZONE_MB=4 ./trace-heat.sh
set -e

DURATION=${1:-${DURATION:-300}}
WINDOW=${WINDOW:-20}
ZONE_MB=${ZONE_MB:-16}
PART=${PART:-mmcblk0p66}
DISK=${DISK:-mmcblk0}
OUT=${OUT:-/tmp/trace-zones-$PART.txt}
TOPOUT=${TOPOUT:-/tmp/trace-top-$PART.txt}

T=/sys/kernel/debug/tracing
EV=$T/events/block/block_bio_queue
ACC=/tmp/.heat-acc.$$
COMM=/tmp/.heat-comm.$$

PSTART=$(cat /sys/class/block/$PART/start)
PSIZE=$(cat /sys/class/block/$PART/size)
DEVT=$(cat /sys/class/block/$DISK/dev)
ZSECT=$((ZONE_MB * 2048))
NZ=$(( (PSIZE + ZSECT - 1) / ZSECT ))

# Whole-disk dev_t: MKDEV uses 20 minor bits. The partition's own major
# (259) is NOT what block_bio_queue reports - the bio has already been
# remapped onto the disk.
MAJ=${DEVT%%:*}
MIN=${DEVT##*:}
FILTER=$((MAJ * 1048576 + MIN))

WAS_ON=$(cat $EV/enable)
cleanup() {
    echo "$WAS_ON" > $EV/enable 2>/dev/null || true
    echo 0 > $EV/filter 2>/dev/null || true
    rm -f "$ACC" "$COMM"
}
trap cleanup EXIT

echo "part $PART start=$PSTART size=$PSIZE" >&2
echo "zones $NZ x $ZONE_MB MB, filter dev==$FILTER ($DEVT), ${DURATION}s in ${WINDOW}s windows" >&2

: > "$ACC"
: > "$COMM"
echo "dev==$FILTER" > $EV/filter
OVER=0
ELAPSED=0

while [ $ELAPSED -lt $DURATION ]; do
    echo > $T/trace
    echo 1 > $EV/enable
    sleep $WINDOW
    echo 0 > $EV/enable

    # One pass over the snapshot, emitting both outputs: two passes over a
    # multi-megabyte trace is the difference between keeping up and not on
    # a Kryo 300. A bio can straddle a zone boundary, so split it the same
    # way the kernel module does.
    awk -v ps="$PSTART" -v sz="$PSIZE" -v zs="$ZSECT" \
        -v acc="$ACC" -v comm="$COMM" '
        /block_bio_queue:/ {
            for (i = 1; i <= NF; i++) if ($i == "block_bio_queue:") break
            rwbs = $(i+2); sec = $(i+3) + 0; nr = $(i+5) + 0
            if (nr <= 0) next
            rel = sec - ps
            if (rel < 0 || rel >= sz) next
            # Attribute only writes inside this partition. Filtering on the
            # whole-disk dev also catches traffic from other partitions, so
            # without this the rootfs journal shows up as a top writer.
            # busybox awk mangles a [\[\]] class; strip them separately
            if (index(rwbs, "W") && !index(rwbs, "D")) {
                c = $(i+6); gsub(/\[/, "", c); gsub(/\]/, "", c); w[c] += nr
            }
            k = (index(rwbs, "D") ? 4 : (index(rwbs, "W") ? 3 : (index(rwbs, "R") ? 2 : 0)))
            if (!k) next
            n = nr; off = rel
            while (n > 0) {
                z = int(off / zs)
                room = zs - (off % zs)
                chunk = (n < room) ? n : room
                a[z, k] += chunk
                off += chunk; n -= chunk
            }
        }
        END {
            for (key in a) { split(key, p, SUBSEP); print p[1], p[2], a[key] >> acc }
            for (c in w) print c, w[c] >> comm
        }' $T/trace

    for c in $T/per_cpu/cpu*/stats; do
        o=$(awk '/^overrun:/ { print $2 }' "$c")
        OVER=$((OVER + ${o:-0}))
    done

    ELAPSED=$((ELAPSED + WINDOW))
    printf '\r  %ss/%ss  events dropped so far: %s' "$ELAPSED" "$DURATION" "$OVER" >&2
done
echo >&2

# flushes: block_bio_queue carries no flush-only bios worth counting here,
# so the field exists purely to keep the format identical to dm-heat's.
{
    echo "# zone_mb=$ZONE_MB nr_zones=$NZ flushes=0"
    echo "# zone read_sect write_sect discard_sect"
    awk '{ a[$1 SUBSEP $2] += $3; if ($1 > mx) mx = $1 }
         END {
             for (z = 0; z <= mx; z++) {
                 r = a[z SUBSEP 2] + 0; w = a[z SUBSEP 3] + 0; d = a[z SUBSEP 4] + 0
                 if (r || w || d) print z, r, w, d
             }
         }' "$ACC"
} > "$OUT"

awk '{ s[$1] += $2 } END { for (c in s) print s[c], c }' "$COMM" | sort -rn | head -15 > "$TOPOUT"

echo >&2
echo "zones written: $OUT  ($(grep -vc '^#' "$OUT") zones touched)" >&2
echo "top writers:  $TOPOUT" >&2
[ "$OVER" -gt 0 ] && echo "WARNING: $OVER events dropped by the ring buffer - counts understate" >&2
echo "--- top write sources (sectors, process) ---" >&2
cat "$TOPOUT" >&2
