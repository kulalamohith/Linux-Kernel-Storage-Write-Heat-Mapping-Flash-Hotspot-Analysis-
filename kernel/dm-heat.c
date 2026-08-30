// SPDX-License-Identifier: GPL-2.0
/*
 * dm-heat - per-zone I/O distribution counter for the block layer.
 *
 * Sits transparently between a filesystem and a block device, counts the
 * sectors of every bio into a zone bucket, and forwards the bio unchanged.
 *
 * Table line:  <start> <len> heat <backing-dev> <zone-size-MB>
 * Histogram:   /sys/kernel/debug/dm-heat/<name>/zones
 * Reset:       echo 1 > /sys/kernel/debug/dm-heat/<name>/reset
 */

#include <linux/module.h>
#include <linux/device-mapper.h>
#include <linux/debugfs.h>
#include <linux/seq_file.h>
#include <linux/vmalloc.h>
#include <linux/log2.h>
#include <linux/version.h>

#define DM_MSG_PREFIX "heat"

/* Sectors are 512B; a zone must be a power-of-two multiple of the eMMC
 * erase-group size (4 MB on the QCS605 target). Below that the numbers
 * describe something the flash cannot act on. */
#define HEAT_MIN_ZONE_MB 4
/* zmb << 11 must not overflow 32 bits; 4 GB zones are already absurd. */
#define HEAT_MAX_ZONE_MB 4096

struct zctr {
	u64 rd;         /* sectors read */
	u64 wr;         /* sectors written */
	u64 di;         /* sectors discarded */
};

/* alloc_percpu() caps at PCPU_MIN_UNIT_SIZE (32K), far too small for tens
 * of thousands of zones - so we keep a per-CPU *pointer* to a vzalloc'd
 * array instead of a per-CPU array. */
struct zctr_ptr {
	struct zctr *p;
};

struct heat_c {
	struct dm_dev           *dev;
	unsigned int            zshift;         /* log2(sectors per zone) */
	unsigned int            nr_zones;
	unsigned int            zone_mb;
	struct zctr_ptr __percpu *pcp;
	atomic64_t              flushes;
	struct dentry           *dbg;
};

static struct dentry *heat_root;

/* ---------------------------------------------------------------- */

static void heat_acct(struct heat_c *hc, sector_t off, unsigned int n, int op)
{
	unsigned int zsect = 1u << hc->zshift;
	struct zctr *base = this_cpu_ptr(hc->pcp)->p;

	/* max_sectors_kb is 512 on the target, so with a >=4MB zone this
	 * loop runs at most twice. Kept general anyway. */
	while (n) {
		unsigned int idx = off >> hc->zshift;
		unsigned int room = zsect - (off & (zsect - 1));
		unsigned int chunk = min(n, room);
		struct zctr *z;

		if (idx >= hc->nr_zones)
			break;
		z = base + idx;

		if (op == REQ_OP_READ)
			z->rd += chunk;
		else if (op == REQ_OP_DISCARD)
			z->di += chunk;
		else
			z->wr += chunk;

		off += chunk;
		n -= chunk;
	}
}

static int heat_map(struct dm_target *ti, struct bio *bio)
{
	struct heat_c *hc = ti->private;
	sector_t off = dm_target_offset(ti, bio->bi_iter.bi_sector);
	unsigned int n = bio_sectors(bio);

	if (bio->bi_opf & REQ_PREFLUSH)
		atomic64_inc(&hc->flushes);

	if (n) {
		/* Counters are per-CPU and unsynchronised: a stats update
		 * lost to an IRQ on the same CPU is acceptable here, and
		 * avoiding atomics is the point. */
		preempt_disable();
		heat_acct(hc, off, n, bio_op(bio));
		preempt_enable();
	}

#if LINUX_VERSION_CODE >= KERNEL_VERSION(4, 14, 0)
	bio_set_dev(bio, hc->dev->bdev);
#else
	bio->bi_bdev = hc->dev->bdev;
#endif
	bio->bi_iter.bi_sector = off;

	return DM_MAPIO_REMAPPED;
}

/* ---------------------------------------------------------------- */

static void heat_sum(struct heat_c *hc, unsigned int idx, struct zctr *out)
{
	int cpu;

	memset(out, 0, sizeof(*out));
	for_each_possible_cpu(cpu) {
		struct zctr *z = per_cpu_ptr(hc->pcp, cpu)->p + idx;

		out->rd += z->rd;
		out->wr += z->wr;
		out->di += z->di;
	}
}

static void *hz_start(struct seq_file *m, loff_t *pos)
{
	struct heat_c *hc = m->private;

	if (*pos == 0)
		seq_printf(m, "# zone_mb=%u nr_zones=%u flushes=%lld\n"
			      "# zone read_sect write_sect discard_sect\n",
			   hc->zone_mb, hc->nr_zones,
			   (long long)atomic64_read(&hc->flushes));
	return *pos < hc->nr_zones ? pos : NULL;
}

static void *hz_next(struct seq_file *m, void *v, loff_t *pos)
{
	struct heat_c *hc = m->private;

	return ++(*pos) < hc->nr_zones ? pos : NULL;
}

static void hz_stop(struct seq_file *m, void *v) { }

static int hz_show(struct seq_file *m, void *v)
{
	struct heat_c *hc = m->private;
	unsigned int idx = *(loff_t *)v;
	struct zctr t;

	heat_sum(hc, idx, &t);
	if (t.rd | t.wr | t.di)
		seq_printf(m, "%u %llu %llu %llu\n", idx, t.rd, t.wr, t.di);
	return 0;
}

static const struct seq_operations hz_seq_ops = {
	.start = hz_start,
	.next  = hz_next,
	.stop  = hz_stop,
	.show  = hz_show,
};

static int hz_open(struct inode *ino, struct file *f)
{
	int r = seq_open(f, &hz_seq_ops);

	if (!r)
		((struct seq_file *)f->private_data)->private = ino->i_private;
	return r;
}

static const struct file_operations hz_fops = {
	.owner   = THIS_MODULE,
	.open    = hz_open,
	.read    = seq_read,
	.llseek  = seq_lseek,
	.release = seq_release,
};

static ssize_t rst_write(struct file *f, const char __user *buf,
			 size_t len, loff_t *off)
{
	struct heat_c *hc = f->f_inode->i_private;
	int cpu;

	for_each_possible_cpu(cpu)
		memset(per_cpu_ptr(hc->pcp, cpu)->p, 0,
		       hc->nr_zones * sizeof(struct zctr));
	atomic64_set(&hc->flushes, 0);
	return len;
}

static const struct file_operations rst_fops = {
	.owner = THIS_MODULE,
	.write = rst_write,
};

/* ---------------------------------------------------------------- */

static void heat_free(struct heat_c *hc)
{
	int cpu;

	if (hc->pcp) {
		for_each_possible_cpu(cpu)
			vfree(per_cpu_ptr(hc->pcp, cpu)->p);
		free_percpu(hc->pcp);
	}
	kfree(hc);
}

static int heat_ctr(struct dm_target *ti, unsigned int argc, char **argv)
{
	struct heat_c *hc;
	unsigned int zmb, zsect;
	size_t bytes;
	char dummy;
	int cpu, r;

	if (argc != 2) {
		ti->error = "usage: <backing-dev> <zone-size-MB>";
		return -EINVAL;
	}
	if (sscanf(argv[1], "%u%c", &zmb, &dummy) != 1 ||
	    zmb < HEAT_MIN_ZONE_MB || zmb > HEAT_MAX_ZONE_MB ||
	    !is_power_of_2(zmb)) {
		ti->error = "zone size must be a power of 2, 4..4096 MB";
		return -EINVAL;
	}

	hc = kzalloc(sizeof(*hc), GFP_KERNEL);
	if (!hc) {
		ti->error = "no memory";
		return -ENOMEM;
	}

	zsect         = zmb << 11;              /* MB -> 512B sectors */
	hc->zone_mb   = zmb;
	hc->zshift    = ilog2(zsect);
	hc->nr_zones  = DIV_ROUND_UP_ULL(ti->len, zsect);
	atomic64_set(&hc->flushes, 0);

	r = dm_get_device(ti, argv[0], dm_table_get_mode(ti->table), &hc->dev);
	if (r) {
		ti->error = "backing device lookup failed";
		goto bad;
	}

	hc->pcp = alloc_percpu(struct zctr_ptr);
	if (!hc->pcp) {
		ti->error = "no memory";
		r = -ENOMEM;
		goto bad;
	}
	bytes = (size_t)hc->nr_zones * sizeof(struct zctr);
	for_each_possible_cpu(cpu) {
		void *p = vzalloc(bytes);

		if (!p) {
			ti->error = "no memory for zone counters";
			r = -ENOMEM;
			goto bad;
		}
		per_cpu_ptr(hc->pcp, cpu)->p = p;
	}

	if (heat_root) {
		const char *nm = dm_device_name(dm_table_get_md(ti->table));

		hc->dbg = debugfs_create_dir(nm, heat_root);
		if (!IS_ERR_OR_NULL(hc->dbg)) {
			debugfs_create_file("zones", 0400, hc->dbg, hc,
					    &hz_fops);
			debugfs_create_file("reset", 0200, hc->dbg, hc,
					    &rst_fops);
		}
	}

	ti->num_flush_bios   = 1;
	ti->num_discard_bios = 1;
	ti->private = hc;

	DMINFO("%u zones of %u MB over %llu sectors",
	       hc->nr_zones, zmb, (unsigned long long)ti->len);
	return 0;
bad:
	if (hc->dev)
		dm_put_device(ti, hc->dev);
	heat_free(hc);
	return r;
}

static void heat_dtr(struct dm_target *ti)
{
	struct heat_c *hc = ti->private;

	if (!IS_ERR_OR_NULL(hc->dbg))
		debugfs_remove_recursive(hc->dbg);
	dm_put_device(ti, hc->dev);
	heat_free(hc);
}

static void heat_status(struct dm_target *ti, status_type_t type,
			unsigned int flags, char *result, unsigned int maxlen)
{
	struct heat_c *hc = ti->private;
	u64 rd = 0, wr = 0, di = 0;
	unsigned int i, sz = 0;

	switch (type) {
	case STATUSTYPE_INFO:
		for (i = 0; i < hc->nr_zones; i++) {
			struct zctr t;

			heat_sum(hc, i, &t);
			rd += t.rd;
			wr += t.wr;
			di += t.di;
		}
		DMEMIT("%u %u %llu %llu %llu %lld", hc->nr_zones, hc->zone_mb,
		       rd, wr, di, (long long)atomic64_read(&hc->flushes));
		break;
	case STATUSTYPE_TABLE:
		DMEMIT("%s %u", hc->dev->name, hc->zone_mb);
		break;
	default:
		break;
	}
}

/* Without this callback DM cannot stack the backing device's queue limits
 * (max_sectors, discard_granularity), and dm_table_supports_discards() will
 * refuse to advertise discard on the mapped device - so num_discard_bios
 * alone would leave the discard counters permanently zero. */
static int heat_iterate_devices(struct dm_target *ti,
				iterate_devices_callout_fn fn, void *data)
{
	struct heat_c *hc = ti->private;

	/* We map the backing device identically from sector 0. */
	return fn(ti, hc->dev, 0, ti->len, data);
}

static struct target_type heat_target = {
	.name    = "heat",
	.version = {1, 0, 0},
	.module  = THIS_MODULE,
	.ctr     = heat_ctr,
	.dtr     = heat_dtr,
	.map     = heat_map,
	.status  = heat_status,
	.iterate_devices = heat_iterate_devices,
};

static int __init dm_heat_init(void)
{
	int r;

	heat_root = debugfs_create_dir("dm-heat", NULL);

	r = dm_register_target(&heat_target);
	if (r < 0) {
		debugfs_remove_recursive(heat_root);
		DMERR("register failed %d", r);
	}
	return r;
}

static void __exit dm_heat_exit(void)
{
	dm_unregister_target(&heat_target);
	debugfs_remove_recursive(heat_root);
}

module_init(dm_heat_init);
module_exit(dm_heat_exit);

MODULE_DESCRIPTION(DM_NAME " per-zone I/O distribution counter");
MODULE_AUTHOR("Kulala Mohith");
MODULE_LICENSE("GPL");
