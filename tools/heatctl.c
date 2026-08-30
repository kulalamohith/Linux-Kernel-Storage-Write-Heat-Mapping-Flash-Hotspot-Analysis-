// SPDX-License-Identifier: GPL-2.0
/*
 * heatctl - minimal device-mapper control for dm-heat.
 *
 * The QCS605 target image has /dev/mapper/control but no dmsetup, so we
 * drive the DM ioctl interface directly rather than cross-compiling lvm2.
 *
 *   heatctl create <name> <backing-dev> <zone-mb>
 *   heatctl status <name>
 *   heatctl remove <name>
 *
 * Build: gcc -O2 -Wall -static -o heatctl heatctl.c
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <linux/dm-ioctl.h>

/* linux/fs.h is absent from the target's sysroot, and this is the only
 * thing we wanted from it. */
#ifndef BLKGETSIZE64
#define BLKGETSIZE64 _IOR(0x12, 114, size_t)
#endif

#define CTL   "/dev/mapper/control"
#define BUFSZ 8192

static char buf[BUFSZ] __attribute__((aligned(8)));

static void hdr(size_t size, const char *name)
{
	struct dm_ioctl *d = (struct dm_ioctl *)buf;

	memset(buf, 0, size);
	d->version[0] = DM_VERSION_MAJOR;
	d->version[1] = 0;
	d->version[2] = 0;
	d->data_size  = size;
	d->data_start = sizeof(*d);
	if (name)
		snprintf(d->name, DM_NAME_LEN, "%s", name);
}

static int call(int fd, unsigned long req, const char *what)
{
	if (ioctl(fd, req, buf) < 0) {
		fprintf(stderr, "%s: %s\n", what, strerror(errno));
		return -1;
	}
	return 0;
}

static uint64_t dev_sectors(const char *path)
{
	uint64_t bytes = 0;
	int fd = open(path, O_RDONLY);

	if (fd < 0) {
		fprintf(stderr, "open %s: %s\n", path, strerror(errno));
		return 0;
	}
	if (ioctl(fd, BLKGETSIZE64, &bytes) < 0) {
		fprintf(stderr, "BLKGETSIZE64: %s\n", strerror(errno));
		bytes = 0;
	}
	close(fd);
	return bytes >> 9;
}

/* dm_ioctl.dev is new_encode_dev() format, not a raw dev_t. */
static void decode_dev(uint64_t v, unsigned int *maj, unsigned int *min)
{
	*maj = (v & 0xfff00) >> 8;
	*min = (v & 0xff) | ((v >> 12) & 0xfff00);
}

/* devtmpfs gives us /dev/block/dm-<minor> for free, but /dev/mapper/<name>
 * is a udev artefact and udev is not on the target image. */
static void ensure_node(const char *name, uint64_t devno)
{
	unsigned int maj, min;
	char path[64];
	struct stat st;

	decode_dev(devno, &maj, &min);
	printf("dm device  %u:%u  (/dev/block/dm-%u)\n", maj, min, min);

	snprintf(path, sizeof(path), "/dev/mapper/%s", name);
	if (stat(path, &st) == 0)
		return;
	mkdir("/dev/mapper", 0755);
	if (mknod(path, S_IFBLK | 0600, makedev(maj, min)) < 0)
		fprintf(stderr, "mknod %s: %s - use /dev/block/dm-%u\n",
			path, strerror(errno), min);
	else
		printf("created    %s\n", path);
}

static int do_create(int fd, const char *name, const char *dev, const char *zmb)
{
	struct dm_ioctl *d;
	struct dm_target_spec *sp;
	uint64_t sectors = dev_sectors(dev);
	uint64_t devno;
	char *params;
	int plen;

	if (!sectors)
		return 1;

	hdr(sizeof(struct dm_ioctl), name);
	if (call(fd, DM_DEV_CREATE, "DM_DEV_CREATE"))
		return 1;
	devno = ((struct dm_ioctl *)buf)->dev;

	hdr(BUFSZ, name);
	d = (struct dm_ioctl *)buf;
	d->target_count = 1;

	sp = (struct dm_target_spec *)(buf + sizeof(*d));
	sp->sector_start = 0;
	sp->length = sectors;
	sp->status = 0;
	snprintf(sp->target_type, DM_MAX_TYPE_NAME, "heat");

	params = (char *)(sp + 1);
	plen = snprintf(params, 256, "%s %s", dev, zmb);
	if (plen < 0 || plen >= 256) {
		fprintf(stderr, "table params too long\n");
		hdr(sizeof(struct dm_ioctl), name);
		ioctl(fd, DM_DEV_REMOVE, buf);
		return 1;
	}
	sp->next = (sizeof(*sp) + plen + 1 + 7) & ~7UL;

	if (call(fd, DM_TABLE_LOAD, "DM_TABLE_LOAD")) {
		hdr(sizeof(struct dm_ioctl), name);
		ioctl(fd, DM_DEV_REMOVE, buf);
		return 1;
	}

	hdr(sizeof(struct dm_ioctl), name);
	if (call(fd, DM_DEV_SUSPEND, "DM_DEV_SUSPEND (resume)"))
		return 1;

	printf("mapped     %llu sectors, %s MB zones\n",
	       (unsigned long long)sectors, zmb);
	ensure_node(name, devno);
	return 0;
}

static int do_status(int fd, const char *name)
{
	struct dm_ioctl *d;
	struct dm_target_spec *sp;
	unsigned long long rd, wr, di, fl;
	unsigned int nz, zmb;

	hdr(BUFSZ, name);
	if (call(fd, DM_TABLE_STATUS, "DM_TABLE_STATUS"))
		return 1;

	d = (struct dm_ioctl *)buf;
	if (!d->target_count) {
		fprintf(stderr, "no table loaded\n");
		return 1;
	}
	sp = (struct dm_target_spec *)(buf + d->data_start);

	if (sscanf((char *)(sp + 1), "%u %u %llu %llu %llu %llu",
		   &nz, &zmb, &rd, &wr, &di, &fl) != 6) {
		fprintf(stderr, "unexpected status: %s\n", (char *)(sp + 1));
		return 1;
	}

	printf("zones      %u x %u MB\n", nz, zmb);
	printf("read       %llu sectors (%.1f MB)\n", rd, rd / 2048.0);
	printf("written    %llu sectors (%.1f MB)\n", wr, wr / 2048.0);
	printf("discarded  %llu sectors (%.1f MB)\n", di, di / 2048.0);
	printf("flushes    %llu\n", fl);
	return 0;
}

static int do_remove(int fd, const char *name)
{
	char path[64];

	hdr(sizeof(struct dm_ioctl), name);
	if (call(fd, DM_DEV_REMOVE, "DM_DEV_REMOVE"))
		return 1;

	/* Drop the node we may have created. On a udev host it is already
	 * gone and the failure is uninteresting. */
	snprintf(path, sizeof(path), "/dev/mapper/%s", name);
	unlink(path);
	return 0;
}

int main(int argc, char **argv)
{
	int fd, r;

	if (argc < 3)
		goto usage;

	fd = open(CTL, O_RDWR);
	if (fd < 0) {
		fprintf(stderr, "open %s: %s\n", CTL, strerror(errno));
		return 1;
	}

	if (!strcmp(argv[1], "create") && argc == 5)
		r = do_create(fd, argv[2], argv[3], argv[4]);
	else if (!strcmp(argv[1], "status") && argc == 3)
		r = do_status(fd, argv[2]);
	else if (!strcmp(argv[1], "remove") && argc == 3)
		r = do_remove(fd, argv[2]);
	else
		goto usage_close;

	close(fd);
	return r;

usage_close:
	close(fd);
usage:
	fprintf(stderr,
		"usage: %s create <name> <backing-dev> <zone-mb>\n"
		"       %s status <name>\n"
		"       %s remove <name>\n",
		argv[0], argv[0], argv[0]);
	return 1;
}
