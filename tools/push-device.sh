#!/bin/sh
# Push a file to the camera over a link that will not sustain a large
# upload. scp dies part-way and even tar-over-ssh truncates around 32 KB,
# so: gzip, split, append chunk by chunk in separate connections, verify
# the size after every chunk, and check the md5 at the end.
#
#   ./push-device.sh ../kernel/dm-heat.ko /opt/dmheat/dm-heat.ko
#   HOST=172.16.17.60 PW=root ./push-device.sh <local> <remote>
set -e

LOCAL=$1
REMOTE=$2
HOST=${HOST:-172.16.17.60}
USER=${USER_:-root}
PW=${PW:-root}
CHUNK=${CHUNK:-24576}

[ -f "$LOCAL" ] && [ -n "$REMOTE" ] || {
    echo "usage: $0 <local-file> <remote-path>"; exit 1; }
command -v sshpass >/dev/null || { echo "need sshpass"; exit 1; }

OPT="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null"
OPT="$OPT -o ConnectTimeout=20 -o LogLevel=ERROR"
R() { sshpass -p "$PW" ssh $OPT "$USER@$HOST" "$@"; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
gzip -9c "$LOCAL" > "$TMP/f.gz"
split -b "$CHUNK" -d -a 3 "$TMP/f.gz" "$TMP/part."
WANT=$(md5sum "$TMP/f.gz" | cut -d' ' -f1)
echo "$(basename "$LOCAL"): $(stat -c%s "$LOCAL") -> $(stat -c%s "$TMP/f.gz") gz in $(ls "$TMP"/part.* | wc -l) chunks"

R "mkdir -p '$(dirname "$REMOTE")'; rm -f '$REMOTE.gz' '$REMOTE'"
exp=0
for f in "$TMP"/part.*; do
    exp=$((exp + $(stat -c%s "$f")))
    ok=0
    for try in 1 2 3 4 5; do
        if sshpass -p "$PW" ssh $OPT "$USER@$HOST" "cat >> '$REMOTE.gz'" < "$f"; then
            got=$(R "stat -c%s '$REMOTE.gz'" | tr -d '\r')
            [ "$got" = "$exp" ] && { ok=1; break; }
            echo "  $(basename "$f"): $got != $exp, rolling back"
            R "head -c $((exp - $(stat -c%s "$f"))) '$REMOTE.gz' > '$REMOTE.t' && mv '$REMOTE.t' '$REMOTE.gz'"
        fi
        sleep 2
    done
    [ $ok = 1 ] || { echo "FAILED at $(basename "$f")"; exit 1; }
    printf '\r  %s/%s bytes' "$exp" "$(stat -c%s "$TMP/f.gz")"
done
echo

GOT=$(R "md5sum '$REMOTE.gz'" | cut -d' ' -f1)
[ "$GOT" = "$WANT" ] || { echo "md5 mismatch: $GOT != $WANT"; exit 1; }
R "gunzip -c '$REMOTE.gz' > '$REMOTE' && rm -f '$REMOTE.gz' && chmod +x '$REMOTE' && md5sum '$REMOTE'"
echo "local md5: $(md5sum "$LOCAL" | cut -d' ' -f1)"
