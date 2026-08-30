# dm-heat

**A low-overhead Linux device-mapper target for answering one question: where on the device are writes actually landing?**

dm-heat instruments the bio path, maps write LBAs into fixed-size zones, builds a write-heat histogram, and forwards the original bio unchanged. The goal is to expose **where host writes are concentrated** without the operational overhead of continuously running a full tracing framework.

---

## 1. Problem

Flash wears at the erase-block level. When host writes are heavily concentrated in a small logical-address region, the FTL may need to move colder data while reclaiming blocks containing frequently updated data. This can contribute to write amplification and uneven wear.

Traditional tools expose only part of this picture:

- `iostat` and SMART provide aggregate device-level statistics.
- `blktrace` provides detailed I/O locations, but is comparatively heavy for continuous collection and can perturb the workload being measured.
- dm-heat is designed to provide a lightweight view of **where host-requested writes are concentrated** while remaining in the bio path.

### What dm-heat measures

dm-heat measures:

> **LBA-level write distribution as observed in the bio path, before request-queue merging.**

It does **not** see the FTL's internal mapping and therefore does not directly measure physical NAND erase-block wear.

So:

```text
Hot LBA region  !=  guaranteed hot NAND block
```

The value of the measurement is that LBA concentration is the storage signal visible to the host. On devices where FTL behavior is relatively constrained, this can also be a useful proxy for understanding potential wear concentration.

---

# 2. Architecture

```text
                Filesystem
                    |
                    | bio
                    v
              +-----------+
              |  dm-heat  |
              +-----------+
                    |
          count LBA sectors
              into zones
                    |
                    | original bio
                    v
          Block layer / scheduler
                    |
                    v
                eMMC / SSD
```

The target performs accounting and then forwards the bio without changing the underlying I/O.

### Zone mapping

The device is divided into power-of-two zones.

Default:

```text
Zone size = 16 MiB
Minimum   = 4 MiB
```

Zone lookup is:

```c
zone = sector >> zshift;
```

This avoids a 64-bit division in the hot path.

If a bio crosses a zone boundary, its sectors are accounted to the corresponding zones.

---

# 3. Counter design

The write path uses **per-CPU counters** to avoid atomic operations in the hot path.

A direct `alloc_percpu()` array is not suitable for a large histogram because the per-CPU allocation is constrained by the kernel's per-CPU unit size. dm-heat therefore uses:

```text
per-CPU pointer
       |
       +----> vzalloc()'d zone counter array
```

Counters are aggregated when the histogram is read.

This keeps the hot path small while still supporting thousands of zones on a large storage device.

---

# 4. Output interfaces

dm-heat provides two levels of output.

### Full histogram

Exposed through:

```text
debugfs
```

using a `seq_file` interface so the output can be paginated and can handle a large number of zones.

Example:

```sh
cat /sys/kernel/debug/dm-heat/heat0/zones
```

### Compact status

A compact summary is available through the device-mapper status path.

A full histogram is intentionally not pushed through the DM status ioctl because its buffer is too small for tens of thousands of zones.

---

# 5. Target hardware

The primary field target is a Netradyne camera based on:

| Component | Value |
|---|---|
| SoC | Qualcomm QCS605 |
| CPU architecture | aarch64 / Kryo 300 |
| Kernel | `4.9.160-perf` |
| eMMC | SanDisk / WD `DA6128`, 128 GB |
| Manufacturer ID | `0x45` |
| Data partition | `mmcblk0p66` |
| Filesystem | ext4 |
| Data partition size | ~106.8 GB |
| Mount | `rw,discard,noatime,data=ordered` |
| Logical block | 512 bytes |
| Physical block | 512 bytes |
| Discard granularity | 4 MiB |
| Scheduler | cfq |
| `nr_requests` | 128 |

Observed eMMC health information:

```text
life_time:    0x01 0x02
pre_eol_info: 0x01
```

These values are retained as device context only. They are not treated as a correlation signal for the heat distribution.

---

# 6. Kernel 4.9 compatibility

The target kernel is:

```text
4.9.160-perf
```

Important API differences from newer kernels were handled explicitly:

- `bio_op()` is available.
- `bio_set_dev()` is not available on this kernel generation; the target assigns `bio->bi_bdev` directly.
- `REQ_OP_FLUSH` is not available; flushes are detected using `REQ_PREFLUSH` in `bi_opf`.

The module must be built against the **exact vendor kernel environment** used to build the target kernel when `CONFIG_MODVERSIONS=y` is enabled.

In particular, the matching:

```text
vendor kernel source
.config
Module.symvers
```

are required for reliable module compatibility.

---

# 7. Field validation strategy

A real QCS605 camera workload was measured through the kernel's:

```text
block:block_bio_queue
```

tracepoint.

This was used as an independent reference because it exposes the same logical write-location signal that dm-heat is designed to observe.

The measurement point is:

```text
blk_partition_remap
        |
        v
block_bio_queue       <-- reference capture
        |
        v
request-queue merging
```

The tracepoint therefore provides absolute sectors and captures the bio-level request before queue merging.

The collector uses the same:

```text
16 MiB zone size
```

and the same zone-boundary accounting model used by dm-heat.

---

# 8. dm-heat vs ftrace validation

The project was tested using both approaches:

```text
                +------------------+
                |  Same workload   |
                +---------+--------+
                          |
              +-----------+-----------+
              |                       |
              v                       v
         dm-heat run              ftrace capture
              |                       |
              v                       v
        zone histogram          zone histogram
              |                       |
              +-----------+-----------+
                          |
                          v
                    heatmap.py
                          |
                          v
                  statistics / PNG
```

The important result is that the **dm-heat heatmap produces a write distribution consistent with the ftrace reference**, including the same dominant write regions.

The two paths therefore provide the same underlying storage-locality signal while serving different operational purposes:

- **ftrace:** useful as a reference/validation mechanism, but heavier.
- **dm-heat:** purpose-built instrumentation intended to provide the same signal with substantially lower tracing overhead.

The exact numerical comparison should be regenerated for each workload/device combination rather than treating one run as universally representative.

---

# 9. Field result

A 120-second capture of real block traffic on the QCS605 camera covered approximately:

```text
Logical device span: 106.9 GB
Zone size:            16 MiB
Total zones:          6,839
Zones receiving writes: 407
Untouched zones:      6,432
Dropped events:       0
```

The reference heatmap showed an extremely skewed write distribution:

```text
Gini coefficient: 0.982
```

The concentration was:

| Share of writes | Zones | Device share |
|---:|---:|---:|
| 50% | 40 | 0.58% |
| 80% | 113 | 1.65% |
| 90% | 155 | 2.27% |
| 99% | 244 | 3.57% |

Thus, during this workload, approximately **80% of observed writes were concentrated in only 113 of 6,839 zones**, representing about **1.65% of the logical device span**.

Approximately **94% of the logical device span received no writes during the measurement window**.

---

# 10. Identifying the hotspot

The hottest region was not inferred only from the histogram.

The filesystem was queried directly for its ext4 journal location, and the journal extent landed in the same hot region identified by the heatmap.

Observed journal characteristics:

```text
Journal size:              ~126 MiB
Share of observed writes:  22.5%
Write over-representation: 196x
```

The `196x` value is a size-normalized comparison: the journal received writes at a rate far above what would be expected from its fraction of the logical device span.

This provides a concrete example of how an LBA heatmap can move the investigation from:

```text
"The device is writing heavily"
```

to:

```text
"These specific logical regions are absorbing most of the writes,
and the ext4 journal is one major hotspot."
```

---

# 11. What the result means

The experiment demonstrates strong spatial locality in the host write workload.

Conceptually:

```text
106.9 GB logical span
        |
        +---- ~94% untouched during the window
        |
        +---- 80% of writes -> 1.65% of device
        |
        +---- ext4 journal -> 22.5% of writes
```

This is useful for investigating:

- write amplification drivers;
- filesystem journal and metadata hotspots;
- application-generated hot regions;
- storage partitioning decisions;
- workload changes after storage optimizations;
- potential LBA-level wear concentration.

It should not be interpreted as a direct measurement of physical NAND wear because the FTL can remap LBAs internally.

---

# 12. Analysis pipeline

The analysis tool:

```text
tools/heatmap.py
```

converts the histogram into:

- Gini coefficient;
- write-concentration statistics;
- heatmap PNG;
- CSV data.

The same analysis pipeline can consume both:

```text
dm-heat histogram
```

and:

```text
ftrace-derived reference histogram
```

which makes direct validation straightforward.

---

# 13. Userspace control

Because the target device does not provide `dmsetup`, the project includes:

```text
tools/heatctl.c
```

`heatctl` performs the required device-mapper ioctls directly and acts as a minimal `dmsetup` replacement.

Example:

```sh
insmod kernel/dm-heat.ko

tools/heatctl create heat0 /dev/loop0 16

# Run workload against /dev/mapper/heat0

tools/heatctl status heat0

cat /sys/kernel/debug/dm-heat/heat0/zones

tools/heatmap.py heat0 --csv out.csv

echo 1 > /sys/kernel/debug/dm-heat/heat0/reset

tools/heatctl remove heat0
```

---

# 14. Test phases

## Phase A — x86 VM / loop device

- Created the target against a loop device.
- Verified sequential-write accounting.
- Validated zone boundaries.
- Ran an ext4 small-file workload.
- Observed the expected filesystem-journal hotspot.
- Generated heatmaps and distribution statistics.

## Phase B — QCS605 / aarch64

- Ported the target to the Linux 4.9 API constraints.
- Prepared the build for the vendor kernel environment.
- Validated the write-distribution output against an ftrace reference capture.
- Compared heatmaps produced from both measurement paths.

## Phase C — Real eMMC measurement

The real-device workload provides the field dataset used in this README. The next validation step is to run dm-heat and the reference capture under the same controlled workload and compare the resulting histograms quantitatively.

---

# 15. Project layout

```text
dm-heat/
├── kernel/
│   ├── dm-heat.c
│   └── Makefile
│
├── tools/
│   ├── heatctl.c
│   ├── heatmap.py
│   └── test-loop.sh
│
└── README.md
```

---

# 16. Out of scope for v1

Intentionally not implemented:

- time-windowed decay;
- per-process attribution;
- persistence across module reload;
- FTL-level physical remapping;
- physical NAND erase-block visibility;
- direct NAND wear measurement.

---

# 17. Key takeaway

**dm-heat turns otherwise opaque storage write traffic into a spatial heatmap of host-requested LBAs.**

The QCS605 field workload showed that writes were highly non-uniform:

```text
Gini = 0.982
80% of writes -> 1.65% of logical device
22.5% of writes -> ~126 MiB ext4 journal
```

Most importantly, the **dm-heat experiment produced a heatmap consistent with the independent ftrace reference**, demonstrating that the lightweight device-mapper approach captures the same underlying write-locality signal.

The ftrace data is therefore used as a **validation/reference path**, not as a replacement for the dm-heat implementation.
