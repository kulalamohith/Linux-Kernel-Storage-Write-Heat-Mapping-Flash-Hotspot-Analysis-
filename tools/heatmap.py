#!/usr/bin/env python3
"""Render the dm-heat histogram.

  ./heatmap.py heat0                 # read from debugfs, plot + stats
  ./heatmap.py heat0 --csv out.csv   # also dump raw counters
"""
import argparse
import sys

P = argparse.ArgumentParser()
P.add_argument("name", help="dm device name, e.g. heat0")
P.add_argument("--csv")
P.add_argument("--png", default="heatmap.png")
P.add_argument("--input", help="analyse a saved zones dump instead of debugfs "
                              "(the target has no python/matplotlib)")
a = P.parse_args()

path = a.input or f"/sys/kernel/debug/dm-heat/{a.name}/zones"
zone_mb = nr_zones = 0
rows = {}

try:
    for line in open(path):
        if line.startswith("#"):
            for tok in line[1:].split():
                if tok.startswith("zone_mb="):
                    zone_mb = int(tok.split("=")[1])
                elif tok.startswith("nr_zones="):
                    nr_zones = int(tok.split("=")[1])
            continue
        z, rd, wr, di = (int(x) for x in line.split())
        rows[z] = (rd, wr, di)
except FileNotFoundError:
    sys.exit(f"{path} not found - is the target loaded?")

if not nr_zones:
    sys.exit(f"{path}: no header - unexpected format")
if not rows:
    sys.exit("no I/O recorded yet")

writes = [rows.get(i, (0, 0, 0))[1] for i in range(nr_zones)]
reads = [rows.get(i, (0, 0, 0))[0] for i in range(nr_zones)]
total = sum(writes)

print(f"zones            {nr_zones} x {zone_mb} MB")
print(f"total written    {total / 2048:.1f} MB")
print(f"total read       {sum(reads) / 2048:.1f} MB")
print(f"zones touched    {len(rows)} ({100 * len(rows) / nr_zones:.1f}%)")

# --- skew statistics -------------------------------------------------
# A read-only workload leaves total == 0; every statistic below is a
# fraction of the writes, so there is nothing to say.
if total:
    hot = sorted(writes, reverse=True)
    cum = acc = 0
    for cum, v in enumerate(hot, 1):
        acc += v
        if acc >= 0.8 * total:
            break
    srt = sorted(writes)
    n = len(srt)
    gini = (2 * sum((i + 1) * v for i, v in enumerate(srt)) / (n * total)
            - (n + 1) / n)

    print(f"80% of writes in {cum} zones ({100 * cum / nr_zones:.2f}% of space)")
    print(f"Gini             {gini:.3f}")
    print(f"hottest zone     #{writes.index(max(writes))} "
          f"({max(writes) / 2048:.1f} MB, {100 * max(writes) / total:.1f}%)")
else:
    print("no writes recorded - skew statistics skipped")

if a.csv:
    with open(a.csv, "w") as f:
        f.write("zone,offset_mb,read_sect,write_sect,discard_sect\n")
        for i in range(nr_zones):
            rd, wr, di = rows.get(i, (0, 0, 0))
            f.write(f"{i},{i * zone_mb},{rd},{wr},{di}\n")
    print(f"wrote {a.csv}")

try:
    import matplotlib
    matplotlib.use("Agg")
    import matplotlib.pyplot as plt
except ImportError:
    sys.exit("matplotlib not installed - stats above, no plot")

fig, ax = plt.subplots(2, 1, figsize=(12, 6), sharex=True,
                       gridspec_kw={"height_ratios": [3, 1]})
x = [i * zone_mb / 1024 for i in range(nr_zones)]
ax[0].bar(x, [w / 2048 for w in writes], width=zone_mb / 1024, color="#c0392b")
ax[0].set_ylabel("MB written")
ax[0].set_title(f"dm-heat: write distribution ({a.name})")
ax[1].bar(x, [r / 2048 for r in reads], width=zone_mb / 1024,
          color="#2980b9")
ax[1].set_ylabel("MB read")
ax[1].set_xlabel("device offset (GB)")
fig.tight_layout()
fig.savefig(a.png, dpi=110)
print(f"wrote {a.png}")
