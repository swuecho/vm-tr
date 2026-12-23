/*
 * vmtr_store.c — single-file copy-on-write block store for vm-tr.
 */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE
#include <sys/clonefile.h>
#elif defined(__linux__)
#define _GNU_SOURCE
#include <linux/falloc.h>
#include <linux/fs.h>
#include <sys/ioctl.h>
#endif

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include "vmtr_store.h"

typedef struct BlkList
{
	uint32_t   *v;
	size_t		n;
	size_t		cap;
} BlkList;

struct VmtrStore
{
	int			fd;
	int			read_only;
	pthread_rwlock_t lock;
	VmtrHead	head;
	int			head_slot;
	uint64_t	gen;			/* current uncommitted generation */
	uint64_t	disk_blocks;
	uint32_t	nmaps;
	uint32_t   *map;			/* logical block -> physical block (0 = sparse) */
	uint8_t    *owned;			/* bitset: 1 if block allocated since the last saved header */
	uint32_t   *map_blks;		/* committed VmtrMap block per map group */
	uint8_t    *dirty_map;		/* 1 if map group changed since head root */
	uint32_t	hwm;			/* next physical block to allocate */
	int			dirty;			/* written or trimmed since the last saved header */
	int			in_drive_cache;	/* the last header may not have reached the drive's medium */
	uint64_t	writes;			/* writes and trims so far */

	/*
	 * Autosaves: a flush saves the block map as a root that the next save replaces, so blocks that
	 * only an autosave used come back. They wait until two newer headers are saved: then neither
	 * header slot leads to them.
	 */
	uint32_t	auto_blk;		/* this session's autosave root (0: none) */
	uint32_t	auto_prev;		/* head root before it */
	uint8_t    *fresh;			/* bitset by physical block: allocated since the last kept root */
	size_t		fresh_bytes;
	BlkList		meta;			/* replaceable blocks of the last saved header */
	BlkList		new_meta;		/* the same for the header being saved */
	BlkList		retired;		/* no longer used since the last saved header */
	BlkList		cooling;		/* no longer used since the header before it */
	BlkList		free;			/* reusable */
};

static void
set_err(char *err, size_t errlen, const char *fmt, ...)
{
	va_list		ap;

	if (!err || errlen == 0)
		return;
	va_start(ap, fmt);
	vsnprintf(err, errlen, fmt, ap);
	va_end(ap);
}

static uint64_t
now_us(void)
{
	struct timeval tv;

	gettimeofday(&tv, NULL);
	return (uint64_t) tv.tv_sec * 1000000ULL + (uint64_t) tv.tv_usec;
}

static int
full_fsync(int fd)
{
#if defined(__APPLE__) && defined(F_FULLFSYNC)
	if (fcntl(fd, F_FULLFSYNC) == 0)
		return 0;
#endif
	return fsync(fd);
}

/* What was written before reaches the drive before what is written after; cheaper than waiting for it. */
static int
barrier_fsync(int fd)
{
#if defined(__APPLE__) && defined(F_BARRIERFSYNC)
	if (fcntl(fd, F_BARRIERFSYNC) == 0)
		return 0;
#endif
	return full_fsync(fd);
}

static int
punch_hole(int fd, uint32_t blk, uint32_t count)
{
	if (count == 0)
		return 0;
#if defined(__APPLE__) && defined(F_PUNCHHOLE)
	struct fpunchhole p = {
		.fp_flags = 0,
		.reserved = 0,
		.fp_offset = (off_t) vmtr_offset(blk),
		.fp_length = (off_t) vmtr_offset(count),
	};
	return fcntl(fd, F_PUNCHHOLE, &p);
#elif defined(__linux__) && defined(FALLOC_FL_PUNCH_HOLE)
	return fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
					 (off_t) vmtr_offset(blk), (off_t) vmtr_offset(count));
#else
	(void) fd;
	(void) blk;
	(void) count;
	return 0;
#endif
}

static int
pread_blk(int fd, uint32_t blk, void *buf)
{
	ssize_t		r = pread(fd, buf, VMTR_BLCKSZ, (off_t) vmtr_offset(blk));

	return r == VMTR_BLCKSZ ? 0 : -1;
}

static int
pwrite_blk(int fd, uint32_t blk, const void *buf)
{
	ssize_t		w = pwrite(fd, buf, VMTR_BLCKSZ, (off_t) vmtr_offset(blk));

	return w == VMTR_BLCKSZ ? 0 : -1;
}

static int
read_best_head(int fd, VmtrHead *out_head, int *out_slot)
{
	uint8_t		b0[VMTR_BLCKSZ],
				b1[VMTR_BLCKSZ];
	VmtrHead   *h0 = (VmtrHead *) b0;
	VmtrHead   *h1 = (VmtrHead *) b1;
	int			v0 = pread_blk(fd, 0, b0) == 0 && vmtr_valid(b0, VMTR_KIND_HEAD) &&
					 h0->magic == VMTR_MAGIC && h0->version == VMTR_VERSION &&
					 h0->blcksz == VMTR_BLCKSZ;
	int			v1 = pread_blk(fd, 1, b1) == 0 && vmtr_valid(b1, VMTR_KIND_HEAD) &&
					 h1->magic == VMTR_MAGIC && h1->version == VMTR_VERSION &&
					 h1->blcksz == VMTR_BLCKSZ;

	if (!v0 && !v1)
		return -1;
	if (v0 && (!v1 || h0->seq >= h1->seq))
	{
		*out_head = *h0;
		if (out_slot)
			*out_slot = 0;
		return 0;
	}
	*out_head = *h1;
	if (out_slot)
		*out_slot = 1;
	return 0;
}

/* Out of memory only leaves the block unused until the next gc. */
static void
blk_push(BlkList *l, uint32_t blk)
{
	if (l->n == l->cap)
	{
		size_t		cap = l->cap ? l->cap * 2 : 256;
		uint32_t   *v = realloc(l->v, cap * sizeof(uint32_t));

		if (!v)
			return;
		l->v = v;
		l->cap = cap;
	}
	l->v[l->n++] = blk;
}

static void
blk_move(BlkList *to, BlkList *from)
{
	for (size_t i = 0; i < from->n; i++)
		blk_push(to, from->v[i]);
	from->n = 0;
}

static uint32_t
alloc_blk(VmtrStore *s)
{
	uint32_t	blk = s->free.n > 0 ? s->free.v[--s->free.n] : s->hwm++;
	size_t		need = (size_t) blk / 8 + 1;

	if (need > s->fresh_bytes)
	{
		size_t		size = need * 2 + 4096;
		uint8_t    *bits = realloc(s->fresh, size);

		if (!bits)
			return blk;			/* counts as kept: never reused */
		memset(bits + s->fresh_bytes, 0, size - s->fresh_bytes);
		s->fresh = bits;
		s->fresh_bytes = size;
	}
	s->fresh[blk >> 3] |= (uint8_t) (1u << (blk & 7));
	return blk;
}

/* A block the current map no longer uses. One that a kept root may use stays. */
static void
retire_blk(VmtrStore *s, uint32_t blk)
{
	if (blk != 0 && (size_t) blk / 8 < s->fresh_bytes && (s->fresh[blk >> 3] >> (blk & 7)) & 1)
		blk_push(&s->retired, blk);
}

/* For blocks that the next saved header replaces. */
static uint32_t
alloc_meta(VmtrStore *s)
{
	uint32_t	blk = alloc_blk(s);

	blk_push(&s->new_meta, blk);
	return blk;
}

static uint32_t
alloc_blk_raw(uint32_t *hwm)
{
	return (*hwm)++;
}

static int
write_stream_raw(int fd, uint32_t *hwm, const void *data, size_t len,
				 uint64_t gen, uint32_t *out_first)
{
	const uint8_t *p = (const uint8_t *) data;
	size_t		nblks;
	uint32_t   *blks;
	uint8_t		buf[VMTR_BLCKSZ];

	if (len == 0)
	{
		*out_first = 0;
		return 0;
	}
	nblks = (len + VMTR_STREAM_DATA - 1) / VMTR_STREAM_DATA;
	blks = malloc(nblks * sizeof(uint32_t));
	if (!blks)
		return -1;
	for (size_t i = 0; i < nblks; i++)
		blks[i] = alloc_blk_raw(hwm);
	for (size_t i = 0; i < nblks; i++)
	{
		VmtrStream *st = (VmtrStream *) buf;
		size_t		off = i * VMTR_STREAM_DATA;
		size_t		chunk = len - off > VMTR_STREAM_DATA ? VMTR_STREAM_DATA : len - off;

		memset(buf, 0, VMTR_BLCKSZ);
		st->next = (i + 1 < nblks) ? blks[i + 1] : 0;
		st->used = (uint32_t) chunk;
		memcpy(st->data, p + off, chunk);
		vmtr_seal(st, VMTR_KIND_STREAM, gen);
		if (pwrite_blk(fd, blks[i], buf) < 0)
		{
			free(blks);
			return -1;
		}
	}
	*out_first = blks[0];
	free(blks);
	return 0;
}

static int
write_stream_store(VmtrStore *s, const void *data, size_t len,
				   uint64_t gen, int replaceable, uint32_t *out_first)
{
	const uint8_t *p = (const uint8_t *) data;
	size_t		nblks;
	uint32_t   *blks;
	uint8_t		buf[VMTR_BLCKSZ];

	if (len == 0)
	{
		*out_first = 0;
		return 0;
	}
	nblks = (len + VMTR_STREAM_DATA - 1) / VMTR_STREAM_DATA;
	blks = malloc(nblks * sizeof(uint32_t));
	if (!blks)
		return -1;
	for (size_t i = 0; i < nblks; i++)
		blks[i] = replaceable ? alloc_meta(s) : alloc_blk(s);
	for (size_t i = 0; i < nblks; i++)
	{
		VmtrStream *st = (VmtrStream *) buf;
		size_t		off = i * VMTR_STREAM_DATA;
		size_t		chunk = len - off > VMTR_STREAM_DATA ? VMTR_STREAM_DATA : len - off;

		memset(buf, 0, VMTR_BLCKSZ);
		st->next = (i + 1 < nblks) ? blks[i + 1] : 0;
		st->used = (uint32_t) chunk;
		memcpy(st->data, p + off, chunk);
		vmtr_seal(st, VMTR_KIND_STREAM, gen);
		if (pwrite_blk(s->fd, blks[i], buf) < 0)
		{
			free(blks);
			return -1;
		}
	}
	*out_first = blks[0];
	free(blks);
	return 0;
}

static uint8_t *
read_stream(int fd, uint32_t first_blk, uint32_t hwm, size_t *out_len)
{
	uint8_t    *out = NULL;
	size_t		len = 0,
				cap = 0;
	uint32_t	blk = first_blk;
	uint32_t	steps = 0;
	uint8_t		buf[VMTR_BLCKSZ];

	*out_len = 0;
	if (first_blk == 0)
		return NULL;
	while (blk != 0)
	{
		VmtrStream *st = (VmtrStream *) buf;

		if (blk < 2 || blk >= hwm || ++steps > hwm)
			goto fail;
		if (pread_blk(fd, blk, buf) < 0 || !vmtr_valid(buf, VMTR_KIND_STREAM))
			goto fail;
		if (st->used > VMTR_STREAM_DATA)
			goto fail;
		if (len + st->used > cap)
		{
			size_t		ncap = cap ? cap * 2 : 16384;

			while (ncap < len + st->used)
				ncap *= 2;
			uint8_t    *tmp = realloc(out, ncap);

			if (!tmp)
				goto fail;
			out = tmp;
			cap = ncap;
		}
		memcpy(out + len, st->data, st->used);
		len += st->used;
		blk = st->next;
	}
	*out_len = len;
	return out;

fail:
	free(out);
	*out_len = SIZE_MAX;
	return NULL;
}

/* offset + len may wrap around: both come from the guest. */
static inline int
in_disk(const VmtrStore *s, uint64_t offset, size_t len)
{
	uint64_t	size = s->disk_blocks * VMTR_BLCKSZ;

	return offset <= size && len <= size - offset;
}

static inline int
bit_get(const uint8_t *bits, uint64_t idx)
{
	return (bits[idx >> 3] >> (idx & 7)) & 1;
}

static inline void
bit_set(uint8_t *bits, uint64_t idx)
{
	bits[idx >> 3] |= (uint8_t) (1u << (idx & 7));
}

static inline void
bit_clr(uint8_t *bits, uint64_t idx)
{
	bits[idx >> 3] &= (uint8_t) ~(1u << (idx & 7));
}

/* Mark all blocks reachable from kept roots into `bits[0..hwm)`. */
static int
mark_reachable(int fd, const VmtrHead *head, uint8_t *bits, uint32_t *problems)
{
	uint32_t	hwm = head->file_hwm;
	uint8_t		buf[VMTR_BLCKSZ];
	size_t		len = 0;
	VmtrRootEnt *ents;

	bit_set(bits, 0);
	bit_set(bits, 1);

	/* Mark root_list stream blocks. */
	{
		uint32_t	b = head->root_list;
		uint32_t	steps = 0;

		while (b != 0)
		{
			VmtrStream *st = (VmtrStream *) buf;

			if (b < 2 || b >= hwm || ++steps > hwm ||
				pread_blk(fd, b, buf) < 0 || !vmtr_valid(buf, VMTR_KIND_STREAM))
			{
				if (problems)
					(*problems)++;
				return -1;
			}
			bit_set(bits, b);
			b = st->next;
		}
	}

	ents = (VmtrRootEnt *) read_stream(fd, head->root_list, hwm, &len);
	if (len != (size_t) head->nroots * sizeof(VmtrRootEnt))
	{
		free(ents);
		if (problems)
			(*problems)++;
		return -1;
	}

	for (uint32_t i = 0; i < head->nroots; i++)
	{
		uint32_t	rblk = ents[i].blk;
		VmtrRoot	root;

		if (rblk < 2 || rblk >= hwm ||
			pread_blk(fd, rblk, buf) < 0 || !vmtr_valid(buf, VMTR_KIND_ROOT))
		{
			if (problems)
				(*problems)++;
			continue;
		}
		bit_set(bits, rblk);
		memcpy(&root, buf, sizeof(root));

		/* Mark optional state stream. */
		uint32_t	sb = root.state_stream;
		uint32_t	steps = 0;

		while (sb != 0)
		{
			VmtrStream *st = (VmtrStream *) buf;

			if (sb < 2 || sb >= hwm || ++steps > hwm ||
				pread_blk(fd, sb, buf) < 0 || !vmtr_valid(buf, VMTR_KIND_STREAM))
			{
				if (problems)
					(*problems)++;
				break;
			}
			if (bit_get(bits, sb))
				break;
			bit_set(bits, sb);
			sb = st->next;
		}

		/* Mark dir -> map -> data blocks. */
		if (root.dir_blk != 0 && (root.dir_blk >= hwm || !bit_get(bits, root.dir_blk)))
		{
			uint8_t		dbuf[VMTR_BLCKSZ];
			VmtrDir    *dir = (VmtrDir *) dbuf;

			if (root.dir_blk < 2 || root.dir_blk >= hwm ||
				pread_blk(fd, root.dir_blk, dbuf) < 0 || !vmtr_valid(dbuf, VMTR_KIND_DIR))
			{
				if (problems)
					(*problems)++;
				continue;
			}
			bit_set(bits, root.dir_blk);
			if (dir->level == 0)
			{
				for (uint32_t m = 0; m < dir->count && m < VMTR_DIR_ENTRIES; m++)
				{
					uint32_t	mblk = dir->ptr[m];

					if (mblk == 0 || (mblk < hwm && bit_get(bits, mblk)))
						continue;
					if (mblk < 2 || mblk >= hwm ||
						pread_blk(fd, mblk, buf) < 0 || !vmtr_valid(buf, VMTR_KIND_MAP))
					{
						if (problems)
							(*problems)++;
						continue;
					}
					bit_set(bits, mblk);
					VmtrMap    *mp = (VmtrMap *) buf;

					for (uint32_t k = 0; k < VMTR_MAP_ENTRIES; k++)
					{
						uint32_t	p = mp->ptr[k];

						if (p == 0)
							continue;
						if (p < 2 || p >= hwm)
						{
							if (problems)
								(*problems)++;
						}
						else
							bit_set(bits, p);
					}
				}
			}
			else if (dir->level == 1)
			{
				for (uint32_t c = 0; c < dir->count && c < VMTR_DIR_ENTRIES; c++)
				{
					uint32_t	cblk = dir->ptr[c];
					uint8_t		cbuf[VMTR_BLCKSZ];
					VmtrDir    *cd = (VmtrDir *) cbuf;

					if (cblk == 0 || (cblk < hwm && bit_get(bits, cblk)))
						continue;
					if (cblk < 2 || cblk >= hwm ||
						pread_blk(fd, cblk, cbuf) < 0 || !vmtr_valid(cbuf, VMTR_KIND_DIR))
					{
						if (problems)
							(*problems)++;
						continue;
					}
					bit_set(bits, cblk);
					for (uint32_t m = 0; m < cd->count && m < VMTR_DIR_ENTRIES; m++)
					{
						uint32_t	mblk = cd->ptr[m];

						if (mblk == 0 || (mblk < hwm && bit_get(bits, mblk)))
							continue;
						if (mblk < 2 || mblk >= hwm ||
							pread_blk(fd, mblk, buf) < 0 || !vmtr_valid(buf, VMTR_KIND_MAP))
						{
							if (problems)
								(*problems)++;
							continue;
						}
						bit_set(bits, mblk);
						VmtrMap    *mp = (VmtrMap *) buf;

						for (uint32_t k = 0; k < VMTR_MAP_ENTRIES; k++)
						{
							uint32_t	p = mp->ptr[k];

							if (p == 0)
								continue;
							if (p < 2 || p >= hwm)
							{
								if (problems)
									(*problems)++;
							}
							else
								bit_set(bits, p);
						}
					}
				}
			}
			else if (problems)
				(*problems)++;
		}
	}

	free(ents);
	return 0;
}

static int
load_dir_into_store(VmtrStore *s, uint32_t dir_blk)
{
	uint8_t		dbuf[VMTR_BLCKSZ];
	uint8_t		mbuf[VMTR_BLCKSZ];
	VmtrDir    *dir = (VmtrDir *) dbuf;

	if (dir_blk == 0)
		return 0;
	if (pread_blk(s->fd, dir_blk, dbuf) < 0 || !vmtr_valid(dbuf, VMTR_KIND_DIR))
		return -1;

	if (dir->level == 0)
	{
		for (uint32_t m = 0; m < dir->count && m < s->nmaps; m++)
		{
			uint32_t	mblk = dir->ptr[m];

			s->map_blks[m] = mblk;
			if (mblk == 0)
				continue;
			if (pread_blk(s->fd, mblk, mbuf) < 0 || !vmtr_valid(mbuf, VMTR_KIND_MAP))
				return -1;
			VmtrMap    *mp = (VmtrMap *) mbuf;
			uint64_t	base = (uint64_t) m * VMTR_MAP_ENTRIES;
			uint64_t	cnt = s->disk_blocks - base > VMTR_MAP_ENTRIES ? VMTR_MAP_ENTRIES : s->disk_blocks - base;

			memcpy(s->map + base, mp->ptr, (size_t) cnt * sizeof(uint32_t));
		}
		return 0;
	}
	else if (dir->level == 1)
	{
		for (uint32_t c = 0; c < dir->count; c++)
		{
			uint8_t		cbuf[VMTR_BLCKSZ];
			VmtrDir    *cd = (VmtrDir *) cbuf;

			if (dir->ptr[c] == 0)
				continue;
			if (pread_blk(s->fd, dir->ptr[c], cbuf) < 0 || !vmtr_valid(cbuf, VMTR_KIND_DIR))
				return -1;
			for (uint32_t j = 0; j < cd->count; j++)
			{
				uint32_t	m = c * VMTR_DIR_ENTRIES + j;
				uint32_t	mblk = cd->ptr[j];

				if (m >= s->nmaps)
					break;
				s->map_blks[m] = mblk;
				if (mblk == 0)
					continue;
				if (pread_blk(s->fd, mblk, mbuf) < 0 || !vmtr_valid(mbuf, VMTR_KIND_MAP))
					return -1;
				VmtrMap    *mp = (VmtrMap *) mbuf;
				uint64_t	base = (uint64_t) m * VMTR_MAP_ENTRIES;
				uint64_t	cnt = s->disk_blocks - base > VMTR_MAP_ENTRIES ? VMTR_MAP_ENTRIES : s->disk_blocks - base;

				memcpy(s->map + base, mp->ptr, (size_t) cnt * sizeof(uint32_t));
			}
		}
		return 0;
	}
	return -1;
}

int
vmtr_create(const char *path, uint64_t disk_bytes, char *err, size_t errlen)
{
	uint64_t	disk_blocks = (disk_bytes + VMTR_BLCKSZ - 1) / VMTR_BLCKSZ;
	int			fd;
	uint32_t	hwm = 2;
	uint8_t		buf[VMTR_BLCKSZ];
	VmtrRoot   *root = (VmtrRoot *) buf;
	VmtrRootEnt ent;
	VmtrHead   *head = (VmtrHead *) buf;
	uint32_t	root_blk,
				root_list = 0;
	uint64_t	ts = now_us();

	if (disk_blocks == 0)
	{
		set_err(err, errlen, "disk size must be > 0");
		return -1;
	}
	fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0600);
	if (fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		return -1;
	}

	memset(buf, 0, VMTR_BLCKSZ);
	root->prev_root = 0;
	root->flags = 0;
	root->time_us = ts;
	root->disk_blocks = disk_blocks;
	root->live_blocks = 0;
	root->dir_blk = 0;
	vmtr_seal(root, VMTR_KIND_ROOT, 1);
	root_blk = alloc_blk_raw(&hwm);
	if (pwrite_blk(fd, root_blk, buf) < 0)
		goto iofail;

	memset(&ent, 0, sizeof(ent));
	ent.blk = root_blk;
	ent.prev = 0;
	ent.gen = 1;
	ent.time_us = ts;
	ent.live_blocks = 0;
	if (write_stream_raw(fd, &hwm, &ent, sizeof(ent), 1, &root_list) < 0)
		goto iofail;
	if (full_fsync(fd) < 0)
		goto iofail;

	memset(buf, 0, VMTR_BLCKSZ);
	head->magic = VMTR_MAGIC;
	head->version = VMTR_VERSION;
	head->blcksz = VMTR_BLCKSZ;
	head->seq = 2;
	head->head_root = root_blk;
	head->top_root = root_blk;
	head->file_hwm = hwm;
	head->root_list = root_list;
	head->nroots = 1;
	head->last_gen = 1;
	head->disk_blocks = disk_blocks;
	vmtr_seal(head, VMTR_KIND_HEAD, 0);
	if (pwrite_blk(fd, 0, buf) < 0)
		goto iofail;
	head->seq = 3;
	vmtr_seal(head, VMTR_KIND_HEAD, 0);
	if (pwrite_blk(fd, 1, buf) < 0 || full_fsync(fd) < 0)
		goto iofail;

	close(fd);
	return 0;

iofail:
	set_err(err, errlen, "%s: %s", path, strerror(errno));
	close(fd);
	unlink(path);
	return -1;
}

VmtrStore *
vmtr_open(const char *path, int read_only, char *err, size_t errlen)
{
	VmtrStore  *s = calloc(1, sizeof(VmtrStore));
	uint8_t		rbuf[VMTR_BLCKSZ];
	VmtrRoot   *root = (VmtrRoot *) rbuf;

	if (!s)
	{
		set_err(err, errlen, "out of memory");
		return NULL;
	}
	s->read_only = read_only;
	s->fd = open(path, read_only ? O_RDONLY : O_RDWR);
	if (s->fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		free(s);
		return NULL;
	}
	if (flock(s->fd, (read_only ? LOCK_SH : LOCK_EX) | LOCK_NB) < 0)
	{
		set_err(err, errlen, "%s: locked by another process", path);
		close(s->fd);
		free(s);
		return NULL;
	}
	if (read_best_head(s->fd, &s->head, &s->head_slot) < 0)
	{
		set_err(err, errlen, "%s: not a valid vmtr v%u file", path, VMTR_VERSION);
		close(s->fd);
		free(s);
		return NULL;
	}
	s->disk_blocks = s->head.disk_blocks;
	s->nmaps = (uint32_t) ((s->disk_blocks + VMTR_MAP_ENTRIES - 1) / VMTR_MAP_ENTRIES);
	s->hwm = s->head.file_hwm;
	s->gen = s->head.last_gen + 1;

	s->map = calloc(s->disk_blocks, sizeof(uint32_t));
	s->owned = calloc((s->disk_blocks + 7) / 8, 1);
	s->map_blks = calloc(s->nmaps ? s->nmaps : 1, sizeof(uint32_t));
	s->dirty_map = calloc(s->nmaps ? s->nmaps : 1, 1);
	if (!s->map || !s->owned || !s->map_blks || !s->dirty_map)
	{
		set_err(err, errlen, "out of memory");
		goto fail;
	}

	if (s->head.head_root != 0)
	{
		if (pread_blk(s->fd, s->head.head_root, rbuf) < 0 ||
			!vmtr_valid(rbuf, VMTR_KIND_ROOT))
		{
			set_err(err, errlen, "%s: corrupt head root %u", path, s->head.head_root);
			goto fail;
		}
		if (load_dir_into_store(s, root->dir_blk) < 0)
		{
			set_err(err, errlen, "%s: corrupt dir/map metadata", path);
			goto fail;
		}
	}

	pthread_rwlock_init(&s->lock, NULL);
	return s;

fail:
	close(s->fd);
	free(s->map);
	free(s->owned);
	free(s->map_blks);
	free(s->dirty_map);
	free(s);
	return NULL;
}

void
vmtr_close(VmtrStore *s)
{
	if (!s)
		return;
	pthread_rwlock_destroy(&s->lock);
	close(s->fd);
	free(s->map);
	free(s->owned);
	free(s->map_blks);
	free(s->dirty_map);
	free(s->fresh);
	free(s->meta.v);
	free(s->new_meta.v);
	free(s->retired.v);
	free(s->cooling.v);
	free(s->free.v);
	free(s);
}

uint64_t
vmtr_disk_bytes(const VmtrStore *s)
{
	return s->disk_blocks * VMTR_BLCKSZ;
}

uint64_t
vmtr_head_gen(const VmtrStore *s)
{
	return s->head.last_gen;
}

uint32_t
vmtr_nroots(const VmtrStore *s)
{
	return s->head.nroots;
}

int
vmtr_read(VmtrStore *s, uint64_t offset, void *buf, size_t len)
{
	uint8_t    *dst = (uint8_t *) buf;
	uint8_t		pbuf[VMTR_BLCKSZ];

	if (!in_disk(s, offset, len))
		return -1;
	pthread_rwlock_rdlock(&s->lock);
	while (len > 0)
	{
		uint64_t	lblk = offset / VMTR_BLCKSZ;
		size_t		boff = (size_t) (offset % VMTR_BLCKSZ);
		size_t		n = VMTR_BLCKSZ - boff;

		if (n > len)
			n = len;
		uint32_t	phys = s->map[lblk];

		if (phys == 0)
			memset(dst, 0, n);
		else if (boff == 0 && n == VMTR_BLCKSZ)
		{
			if (pread_blk(s->fd, phys, dst) < 0)
			{
				pthread_rwlock_unlock(&s->lock);
				return -1;
			}
		}
		else
		{
			if (pread_blk(s->fd, phys, pbuf) < 0)
			{
				pthread_rwlock_unlock(&s->lock);
				return -1;
			}
			memcpy(dst, pbuf + boff, n);
		}
		dst += n;
		offset += n;
		len -= n;
	}
	pthread_rwlock_unlock(&s->lock);
	return 0;
}

int
vmtr_write(VmtrStore *s, uint64_t offset, const void *buf, size_t len)
{
	const uint8_t *src = (const uint8_t *) buf;
	uint8_t		pbuf[VMTR_BLCKSZ];

	if (s->read_only || !in_disk(s, offset, len))
		return -1;
	pthread_rwlock_wrlock(&s->lock);
	s->dirty = 1;
	s->writes++;
	while (len > 0)
	{
		uint64_t	lblk = offset / VMTR_BLCKSZ;
		size_t		boff = (size_t) (offset % VMTR_BLCKSZ);
		size_t		n = VMTR_BLCKSZ - boff;

		if (n > len)
			n = len;

		uint32_t	old_phys = s->map[lblk];
		uint32_t	phys;

		if (bit_get(s->owned, lblk))
			phys = old_phys;
		else
		{
			phys = alloc_blk(s);
			if (boff != 0 || n != VMTR_BLCKSZ)
			{
				if (old_phys == 0)
					memset(pbuf, 0, VMTR_BLCKSZ);
				else if (pread_blk(s->fd, old_phys, pbuf) < 0)
				{
					pthread_rwlock_unlock(&s->lock);
					return -1;
				}
				memcpy(pbuf + boff, src, n);
				if (pwrite_blk(s->fd, phys, pbuf) < 0)
				{
					pthread_rwlock_unlock(&s->lock);
					return -1;
				}
			}
			else if (pwrite_blk(s->fd, phys, src) < 0)
			{
				pthread_rwlock_unlock(&s->lock);
				return -1;
			}
			s->map[lblk] = phys;
			retire_blk(s, old_phys);
			bit_set(s->owned, lblk);
			s->dirty_map[lblk / VMTR_MAP_ENTRIES] = 1;
			src += n;
			offset += n;
			len -= n;
			continue;
		}

		if (boff == 0 && n == VMTR_BLCKSZ)
		{
			if (pwrite_blk(s->fd, phys, src) < 0)
			{
				pthread_rwlock_unlock(&s->lock);
				return -1;
			}
		}
		else
		{
			if (pread_blk(s->fd, phys, pbuf) < 0)
			{
				pthread_rwlock_unlock(&s->lock);
				return -1;
			}
			memcpy(pbuf + boff, src, n);
			if (pwrite_blk(s->fd, phys, pbuf) < 0)
			{
				pthread_rwlock_unlock(&s->lock);
				return -1;
			}
		}
		src += n;
		offset += n;
		len -= n;
	}
	pthread_rwlock_unlock(&s->lock);
	return 0;
}

int
vmtr_trim(VmtrStore *s, uint64_t offset, size_t len)
{
	if (s->read_only || !in_disk(s, offset, len))
		return -1;
	pthread_rwlock_wrlock(&s->lock);
	s->dirty = 1;
	s->writes++;
	uint64_t	start = (offset + VMTR_BLCKSZ - 1) / VMTR_BLCKSZ;
	uint64_t	end = (offset + len) / VMTR_BLCKSZ;

	for (uint64_t b = start; b < end; b++)
	{
		if (s->map[b] != 0)
		{
			if (bit_get(s->owned, b))
				blk_push(&s->free, s->map[b]);	/* in no saved header */
			else
				retire_blk(s, s->map[b]);
			s->map[b] = 0;
			bit_clr(s->owned, b);
			s->dirty_map[b / VMTR_MAP_ENTRIES] = 1;
		}
	}
	pthread_rwlock_unlock(&s->lock);
	return 0;
}

/* Zeros the whole range, unlike a trim, which leaves partly covered blocks as they are. */
int
vmtr_zero(VmtrStore *s, uint64_t offset, size_t len)
{
	static const uint8_t zeros[VMTR_BLCKSZ];

	if (s->read_only || !in_disk(s, offset, len))
		return -1;

	size_t		head = (size_t) ((VMTR_BLCKSZ - offset % VMTR_BLCKSZ) % VMTR_BLCKSZ);

	if (head > len)
		head = len;
	size_t		tail = (len - head) % VMTR_BLCKSZ;

	if (head > 0 && vmtr_write(s, offset, zeros, head) < 0)
		return -1;
	if (tail > 0 && vmtr_write(s, offset + len - tail, zeros, tail) < 0)
		return -1;
	return len > head + tail ? vmtr_trim(s, offset + head, len - head - tail) : 0;
}

static int
write_dir_for_store(VmtrStore *s, uint64_t gen, int autosave, uint32_t *out_dir_blk)
{
	uint8_t		buf[VMTR_BLCKSZ];
	int			any = 0;

	for (uint32_t m = 0; m < s->nmaps; m++)
	{
		if (s->dirty_map[m])
		{
			VmtrMap    *mp = (VmtrMap *) buf;
			uint64_t	base = (uint64_t) m * VMTR_MAP_ENTRIES;
			uint64_t	cnt = s->disk_blocks - base > VMTR_MAP_ENTRIES ? VMTR_MAP_ENTRIES : s->disk_blocks - base;
			int			nonzero = 0;

			for (uint64_t k = 0; k < cnt; k++)
				if (s->map[base + k] != 0)
				{
					nonzero = 1;
					break;
				}
			if (!nonzero)
			{
				retire_blk(s, s->map_blks[m]);
				s->map_blks[m] = 0;
			}
			else
			{
				memset(buf, 0, VMTR_BLCKSZ);
				memcpy(mp->ptr, s->map + base, (size_t) cnt * sizeof(uint32_t));
				vmtr_seal(mp, VMTR_KIND_MAP, gen);
				uint32_t	mblk = alloc_blk(s);

				if (pwrite_blk(s->fd, mblk, buf) < 0)
					return -1;
				retire_blk(s, s->map_blks[m]);
				s->map_blks[m] = mblk;
			}
			s->dirty_map[m] = 0;
		}
		if (s->map_blks[m] != 0)
			any = 1;
	}

	if (!any)
	{
		*out_dir_blk = 0;
		return 0;
	}

	if (s->nmaps <= VMTR_DIR_ENTRIES)
	{
		VmtrDir    *dir = (VmtrDir *) buf;

		memset(buf, 0, VMTR_BLCKSZ);
		dir->count = s->nmaps;
		dir->level = 0;
		memcpy(dir->ptr, s->map_blks, s->nmaps * sizeof(uint32_t));
		vmtr_seal(dir, VMTR_KIND_DIR, gen);
		*out_dir_blk = autosave ? alloc_meta(s) : alloc_blk(s);
		return pwrite_blk(s->fd, *out_dir_blk, buf);
	}
	else
	{
		uint32_t	nchild = (s->nmaps + VMTR_DIR_ENTRIES - 1) / VMTR_DIR_ENTRIES;
		uint32_t   *cblks = calloc(nchild, sizeof(uint32_t));

		if (!cblks)
			return -1;
		for (uint32_t c = 0; c < nchild; c++)
		{
			VmtrDir    *cd = (VmtrDir *) buf;
			uint32_t	base = c * VMTR_DIR_ENTRIES;
			uint32_t	cnt = s->nmaps - base > VMTR_DIR_ENTRIES ? VMTR_DIR_ENTRIES : s->nmaps - base;

			memset(buf, 0, VMTR_BLCKSZ);
			cd->count = cnt;
			cd->level = 0;
			memcpy(cd->ptr, s->map_blks + base, cnt * sizeof(uint32_t));
			vmtr_seal(cd, VMTR_KIND_DIR, gen);
			cblks[c] = autosave ? alloc_meta(s) : alloc_blk(s);
			if (pwrite_blk(s->fd, cblks[c], buf) < 0)
			{
				free(cblks);
				return -1;
			}
		}
		VmtrDir    *top = (VmtrDir *) buf;

		memset(buf, 0, VMTR_BLCKSZ);
		top->count = nchild;
		top->level = 1;
		memcpy(top->ptr, cblks, nchild * sizeof(uint32_t));
		vmtr_seal(top, VMTR_KIND_DIR, gen);
		*out_dir_blk = autosave ? alloc_meta(s) : alloc_blk(s);
		free(cblks);
		return pwrite_blk(s->fd, *out_dir_blk, buf);
	}
}

/*
 * Saves the current block map as the head root, under s->lock. An autosave root is replaced by the
 * next save of the same session; one that a crash leaves behind is a root like any other.
 * `barrier` orders the writes without waiting for the drive.
 */
static int
save_root(VmtrStore *s, int autosave, int barrier, const char *mark,
		  const void *state_buf, size_t state_len, char *err, size_t errlen)
{
	uint8_t		buf[VMTR_BLCKSZ];
	VmtrRoot   *root = (VmtrRoot *) buf;
	uint32_t	dir_blk = 0,
				state_stream = 0,
				root_blk,
				root_list = 0;
	uint32_t	prev = s->auto_blk ? s->auto_prev : s->head.head_root;
	uint64_t	live = 0;
	uint64_t	ts = now_us();
	uint64_t	gen = s->gen;
	size_t		old_len = 0;
	uint32_t	flags = autosave ? VMTR_ROOT_AUTOSAVE : 0;
	int			(*sync_file) (int) = barrier ? barrier_fsync : full_fsync;

	if (write_dir_for_store(s, gen, autosave, &dir_blk) < 0)
	{
		set_err(err, errlen, "write dir failed: %s", strerror(errno));
		return -1;
	}
	if (state_buf && state_len > 0)
	{
		if (write_stream_store(s, state_buf, state_len, gen, 0, &state_stream) < 0)
		{
			set_err(err, errlen, "write state stream failed: %s", strerror(errno));
			return -1;
		}
		flags |= VMTR_ROOT_HAS_STATE;
	}
	if (mark && mark[0])
		flags |= VMTR_ROOT_MARK;

	for (uint64_t b = 0; b < s->disk_blocks; b++)
		if (s->map[b] != 0)
			live++;

	memset(buf, 0, VMTR_BLCKSZ);
	root->prev_root = prev;
	root->flags = flags;
	root->time_us = ts;
	root->disk_blocks = s->disk_blocks;
	root->live_blocks = live;
	root->dir_blk = dir_blk;
	root->state_stream = state_stream;
	root->state_size = state_len;
	if (mark && mark[0])
		snprintf(root->name, sizeof(root->name), "%s", mark);
	vmtr_seal(root, VMTR_KIND_ROOT, gen);
	root_blk = autosave ? alloc_meta(s) : alloc_blk(s);
	if (pwrite_blk(s->fd, root_blk, buf) < 0)
	{
		set_err(err, errlen, "write root failed: %s", strerror(errno));
		return -1;
	}

	VmtrRootEnt *old_ents = (VmtrRootEnt *) read_stream(s->fd, s->head.root_list, s->head.file_hwm, &old_len);

	if (old_len != (size_t) s->head.nroots * sizeof(VmtrRootEnt))
	{
		free(old_ents);
		set_err(err, errlen, "corrupt root list");
		return -1;
	}
	uint32_t	skip = (s->auto_blk && s->head.nroots > 0 && old_ents[0].blk == s->auto_blk) ? 1 : 0;
	uint32_t	nroots = s->head.nroots - skip + 1;
	VmtrRootEnt *new_ents = calloc(nroots, sizeof(VmtrRootEnt));

	if (!new_ents)
	{
		free(old_ents);
		set_err(err, errlen, "out of memory");
		return -1;
	}
	new_ents[0].blk = root_blk;
	new_ents[0].prev = prev;
	new_ents[0].gen = gen;
	new_ents[0].time_us = ts;
	new_ents[0].live_blocks = live;
	new_ents[0].flags = flags;
	if (mark && mark[0])
		snprintf(new_ents[0].name, sizeof(new_ents[0].name), "%s", mark);
	if (nroots > 1)
		memcpy(new_ents + 1, old_ents + skip, (nroots - 1) * sizeof(VmtrRootEnt));
	free(old_ents);

	if (write_stream_store(s, new_ents, nroots * sizeof(VmtrRootEnt), gen, 1, &root_list) < 0 ||
		sync_file(s->fd) < 0)
	{
		free(new_ents);
		set_err(err, errlen, "write root list failed: %s", strerror(errno));
		return -1;
	}
	free(new_ents);

	VmtrHead	head = s->head;

	head.seq++;
	head.head_root = root_blk;
	head.top_root = root_blk;
	head.file_hwm = s->hwm;
	head.root_list = root_list;
	head.nroots = nroots;
	head.last_gen = gen;

	memset(buf, 0, VMTR_BLCKSZ);
	memcpy(buf, &head, sizeof(head));
	vmtr_seal(buf, VMTR_KIND_HEAD, 0);

	int			rc = pwrite_blk(s->fd, (uint32_t) (s->head_slot ^ 1), buf) < 0 ? -1 : sync_file(s->fd);

	/* Also after an error, as the header may have been written: nothing it leads to may change. */
	memset(s->owned, 0, (s->disk_blocks + 7) / 8);
	if (rc < 0)
	{
		set_err(err, errlen, "write header failed: %s", strerror(errno));
		return -1;
	}
	s->head = head;
	s->head_slot ^= 1;
	s->dirty = 0;
	s->in_drive_cache = barrier;

	blk_move(&s->free, &s->cooling);
	blk_move(&s->cooling, &s->retired);
	blk_move(&s->cooling, &s->meta);
	blk_move(&s->meta, &s->new_meta);
	if (autosave)
	{
		s->auto_blk = root_blk;
		s->auto_prev = prev;
	}
	else
	{
		s->auto_blk = 0;
		s->gen = gen + 1;
		if (s->fresh)
			memset(s->fresh, 0, s->fresh_bytes);
	}
	return 0;
}

int
vmtr_commit(VmtrStore *s, const char *mark,
			const void *state_buf, size_t state_len,
			uint64_t *out_gen, char *err, size_t errlen)
{
	if (s->read_only)
	{
		set_err(err, errlen, "store is read-only");
		return -1;
	}
	pthread_rwlock_wrlock(&s->lock);

	uint64_t	gen = s->gen;
	int			rc = save_root(s, 0, 0, mark, state_buf, state_len, err, errlen);

	pthread_rwlock_unlock(&s->lock);
	if (rc == 0 && out_gen)
		*out_gen = gen;
	return rc;
}

/* A guest flush: what was written before it survives a crash of this process or of the Mac. */
int
vmtr_flush(VmtrStore *s)
{
	char		err[256];

	if (s->read_only)
		return 0;
	/* Most of the waiting, with reads and writes still going on. */
	if (full_fsync(s->fd) < 0)
		return -1;
	pthread_rwlock_wrlock(&s->lock);
	int			rc = 0;

	if (s->dirty)
		rc = save_root(s, 1, 0, NULL, NULL, 0, err, sizeof(err));
	else if (s->in_drive_cache && (rc = full_fsync(s->fd)) == 0)
		s->in_drive_cache = 0;

	pthread_rwlock_unlock(&s->lock);
	return rc;
}

int
vmtr_autosave(VmtrStore *s, char *err, size_t errlen)
{
	if (s->read_only)
		return 0;
	pthread_rwlock_rdlock(&s->lock);
	int			dirty = s->dirty;

	pthread_rwlock_unlock(&s->lock);
	if (!dirty)
		return 0;
	if (fsync(s->fd) < 0)
	{
		set_err(err, errlen, "fsync: %s", strerror(errno));
		return -1;
	}
	pthread_rwlock_wrlock(&s->lock);
	int			rc = s->dirty ? save_root(s, 1, 1, NULL, NULL, 0, err, errlen) : 0;

	pthread_rwlock_unlock(&s->lock);
	return rc;
}

uint64_t
vmtr_write_count(VmtrStore *s)
{
	pthread_rwlock_rdlock(&s->lock);
	uint64_t	n = s->writes;

	pthread_rwlock_unlock(&s->lock);
	return n;
}

int
vmtr_read_head_state(VmtrStore *s, uint8_t **out_buf, size_t *out_len,
					 char *err, size_t errlen)
{
	uint8_t		rbuf[VMTR_BLCKSZ];
	VmtrRoot   *root = (VmtrRoot *) rbuf;

	*out_buf = NULL;
	*out_len = 0;
	pthread_rwlock_rdlock(&s->lock);
	if (s->head.head_root == 0)
	{
		pthread_rwlock_unlock(&s->lock);
		return 0;
	}
	if (pread_blk(s->fd, s->head.head_root, rbuf) < 0 || !vmtr_valid(rbuf, VMTR_KIND_ROOT))
	{
		set_err(err, errlen, "corrupt head root");
		pthread_rwlock_unlock(&s->lock);
		return -1;
	}
	if (root->state_stream == 0 || root->state_size == 0)
	{
		pthread_rwlock_unlock(&s->lock);
		return 0;
	}
	size_t		len = 0;
	uint8_t    *data = read_stream(s->fd, root->state_stream, s->head.file_hwm, &len);

	pthread_rwlock_unlock(&s->lock);
	if (len == SIZE_MAX)
	{
		set_err(err, errlen, "corrupt state stream");
		return -1;
	}
	*out_buf = data;
	*out_len = len;
	return 0;
}

static int
find_root_ent(const VmtrRootEnt *ents, uint32_t nroots, const char *target)
{
	char	   *end = NULL;
	unsigned long long gen = strtoull(target, &end, 10);
	int			is_num = (target[0] != '\0' && end && *end == '\0');

	for (uint32_t i = 0; i < nroots; i++)
	{
		if (is_num && ents[i].gen == gen)
			return (int) i;
		if (!is_num && ents[i].name[0] && strcmp(ents[i].name, target) == 0)
			return (int) i;
	}
	return -1;
}

int
vmtr_list_roots(const char *path, VmtrRootEnt **out_ents,
				uint32_t *out_nroots, uint32_t *out_head_blk,
				char *err, size_t errlen)
{
	int			fd = open(path, O_RDONLY);
	VmtrHead	head;
	size_t		len = 0;
	VmtrRootEnt *ents = NULL;

	if (fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		return -1;
	}
	/*
	 * Do not block on LOCK_SH: a running VM holds LOCK_EX for its lifetime.
	 * Dual CRC-32C headers + immutable committed roots allow lock-free reads;
	 * retry briefly in case a live commit is flipping header slots.
	 */
	for (int attempt = 0; attempt < 3; attempt++)
	{
		if (read_best_head(fd, &head, NULL) < 0)
		{
			if (attempt == 2)
			{
				set_err(err, errlen, "%s: not a valid vmtr file", path);
				close(fd);
				return -1;
			}
			usleep(10000);
			continue;
		}
		len = 0;
		ents = (VmtrRootEnt *) read_stream(fd, head.root_list, head.file_hwm, &len);
		if (len == (size_t) head.nroots * sizeof(VmtrRootEnt))
			break;
		free(ents);
		ents = NULL;
		if (attempt == 2)
		{
			set_err(err, errlen, "%s: corrupt root list", path);
			close(fd);
			return -1;
		}
		usleep(10000);
	}
	close(fd);
	*out_ents = ents;
	*out_nroots = head.nroots;
	if (out_head_blk)
		*out_head_blk = head.head_root;
	return 0;
}

int
vmtr_set_head(const char *path, const char *target,
			  uint64_t *out_gen, char *err, size_t errlen)
{
	int			fd = open(path, O_RDWR);
	VmtrHead	head;
	int			slot = 0;
	size_t		len = 0;
	uint8_t		buf[VMTR_BLCKSZ];

	if (fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		return -1;
	}
	if (flock(fd, LOCK_EX | LOCK_NB) < 0)
	{
		set_err(err, errlen, "%s: locked by running VM", path);
		close(fd);
		return -1;
	}
	if (read_best_head(fd, &head, &slot) < 0)
	{
		set_err(err, errlen, "%s: not a valid vmtr file", path);
		close(fd);
		return -1;
	}
	VmtrRootEnt *ents = (VmtrRootEnt *) read_stream(fd, head.root_list, head.file_hwm, &len);

	if (len != (size_t) head.nroots * sizeof(VmtrRootEnt))
	{
		free(ents);
		set_err(err, errlen, "%s: corrupt root list", path);
		close(fd);
		return -1;
	}
	int			idx = find_root_ent(ents, head.nroots, target);

	if (idx < 0)
	{
		free(ents);
		set_err(err, errlen, "root \"%s\" not found", target);
		close(fd);
		return -1;
	}
	head.head_root = ents[idx].blk;
	head.seq++;
	if (out_gen)
		*out_gen = ents[idx].gen;
	free(ents);

	memset(buf, 0, VMTR_BLCKSZ);
	memcpy(buf, &head, sizeof(head));
	vmtr_seal(buf, VMTR_KIND_HEAD, 0);
	if (pwrite_blk(fd, (uint32_t) (slot ^ 1), buf) < 0 || full_fsync(fd) < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		close(fd);
		return -1;
	}
	close(fd);
	return 0;
}

int
vmtr_drop(const char *path, const char *target, char *err, size_t errlen)
{
	int			fd = open(path, O_RDWR);
	VmtrHead	head;
	int			slot = 0;
	size_t		len = 0;
	uint8_t		buf[VMTR_BLCKSZ];

	if (fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		return -1;
	}
	if (flock(fd, LOCK_EX | LOCK_NB) < 0)
	{
		set_err(err, errlen, "%s: locked by running VM", path);
		close(fd);
		return -1;
	}
	if (read_best_head(fd, &head, &slot) < 0)
	{
		set_err(err, errlen, "%s: not a valid vmtr file", path);
		close(fd);
		return -1;
	}
	VmtrRootEnt *ents = (VmtrRootEnt *) read_stream(fd, head.root_list, head.file_hwm, &len);

	if (len != (size_t) head.nroots * sizeof(VmtrRootEnt))
	{
		free(ents);
		set_err(err, errlen, "%s: corrupt root list", path);
		close(fd);
		return -1;
	}
	int			idx = find_root_ent(ents, head.nroots, target);

	if (idx < 0)
	{
		free(ents);
		set_err(err, errlen, "root \"%s\" not found", target);
		close(fd);
		return -1;
	}
	if (ents[idx].blk == head.head_root)
	{
		free(ents);
		set_err(err, errlen, "cannot drop head root \"%s\"; set-head elsewhere first", target);
		close(fd);
		return -1;
	}
	memmove(&ents[idx], &ents[idx + 1], (head.nroots - (uint32_t) idx - 1) * sizeof(VmtrRootEnt));
	head.nroots--;
	head.top_root = head.nroots > 0 ? ents[0].blk : 0;

	uint32_t	hwm = head.file_hwm;
	uint32_t	new_list = 0;

	if (write_stream_raw(fd, &hwm, ents, head.nroots * sizeof(VmtrRootEnt),
						 head.last_gen, &new_list) < 0 ||
		full_fsync(fd) < 0)
	{
		free(ents);
		set_err(err, errlen, "%s: write root list failed", path);
		close(fd);
		return -1;
	}
	free(ents);
	head.root_list = new_list;
	head.file_hwm = hwm;
	head.seq++;

	memset(buf, 0, VMTR_BLCKSZ);
	memcpy(buf, &head, sizeof(head));
	vmtr_seal(buf, VMTR_KIND_HEAD, 0);
	if (pwrite_blk(fd, (uint32_t) (slot ^ 1), buf) < 0 || full_fsync(fd) < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		close(fd);
		return -1;
	}
	close(fd);
	return vmtr_gc(path, NULL, err, errlen);
}

int
vmtr_gc(const char *path, uint64_t *out_freed_blocks, char *err, size_t errlen)
{
	int			fd = open(path, O_RDWR);
	VmtrHead	head;
	int			slot = 0;
	uint8_t    *bits;
	uint32_t	problems = 0;
	uint64_t	freed = 0;

	if (fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		return -1;
	}
	if (flock(fd, LOCK_EX | LOCK_NB) < 0)
	{
		set_err(err, errlen, "%s: locked by running VM", path);
		close(fd);
		return -1;
	}
	if (read_best_head(fd, &head, &slot) < 0)
	{
		set_err(err, errlen, "%s: not a valid vmtr file", path);
		close(fd);
		return -1;
	}
	bits = calloc((head.file_hwm + 7) / 8 + 1, 1);
	if (!bits)
	{
		set_err(err, errlen, "out of memory");
		close(fd);
		return -1;
	}
	/* What cannot be read may lead to blocks that are in use. */
	if (mark_reachable(fd, &head, bits, &problems) < 0 || problems > 0)
	{
		set_err(err, errlen, "%s: damaged (%u problems), so no space was reclaimed; see vm-tr fsck",
				path, problems);
		free(bits);
		close(fd);
		return -1;
	}

	/* Truncate trailing unused blocks, punch holes for interior ones. */
	uint32_t	new_hwm = head.file_hwm;

	while (new_hwm > 2 && !bit_get(bits, new_hwm - 1))
	{
		new_hwm--;
		freed++;
	}

	uint32_t	b = 2;

	while (b < new_hwm)
	{
		if (bit_get(bits, b))
		{
			b++;
			continue;
		}
		uint32_t	start = b;

		while (b < new_hwm && !bit_get(bits, b))
			b++;
		punch_hole(fd, start, b - start);
		freed += (b - start);
	}
	free(bits);

	if (new_hwm < head.file_hwm)
	{
		uint8_t		buf[VMTR_BLCKSZ];

		head.file_hwm = new_hwm;
		head.seq++;
		memset(buf, 0, VMTR_BLCKSZ);
		memcpy(buf, &head, sizeof(head));
		vmtr_seal(buf, VMTR_KIND_HEAD, 0);
		if (pwrite_blk(fd, (uint32_t) (slot ^ 1), buf) < 0 || full_fsync(fd) < 0)
		{
			set_err(err, errlen, "%s: %s", path, strerror(errno));
			close(fd);
			return -1;
		}
		(void) ftruncate(fd, (off_t) vmtr_offset(new_hwm));
	}
	close(fd);
	if (out_freed_blocks)
		*out_freed_blocks = freed;
	return 0;
}

int
vmtr_fsck(const char *path, VmtrFsckResult *out, char *err, size_t errlen)
{
	int			fd = open(path, O_RDONLY);
	VmtrHead	head;
	uint8_t    *bits;
	uint32_t	used = 0;

	memset(out, 0, sizeof(*out));
	if (fd < 0)
	{
		set_err(err, errlen, "%s: %s", path, strerror(errno));
		return -1;
	}
	flock(fd, LOCK_SH);
	if (read_best_head(fd, &head, NULL) < 0)
	{
		set_err(err, errlen, "%s: not a valid vmtr file", path);
		close(fd);
		return -1;
	}
	bits = calloc((head.file_hwm + 7) / 8 + 1, 1);
	if (!bits)
	{
		set_err(err, errlen, "out of memory");
		close(fd);
		return -1;
	}
	mark_reachable(fd, &head, bits, &out->problems);
	for (uint32_t b = 0; b < head.file_hwm; b++)
		if (bit_get(bits, b))
			used++;
	free(bits);
	close(fd);

	out->nroots = head.nroots;
	out->total_blocks = head.file_hwm;
	out->used_blocks = used;
	out->free_blocks = head.file_hwm - used;
	return 0;
}

int
vmtr_branch(const char *src, const char *dst, const char *target,
			int *out_was_cow, char *err, size_t errlen)
{
	int			cloned = 0;

	if (access(dst, F_OK) == 0)
	{
		set_err(err, errlen, "%s: already exists", dst);
		return -1;
	}
#if defined(__APPLE__)
	if (clonefile(src, dst, 0) == 0)
		cloned = 1;
	else if (errno != ENOTSUP && errno != EXDEV && errno != EINVAL)
	{
		set_err(err, errlen, "clonefile %s -> %s: %s", src, dst, strerror(errno));
		return -1;
	}
#elif defined(__linux__)
	{
		int			sfd = open(src, O_RDONLY);
		int			dfd;

		if (sfd < 0)
		{
			set_err(err, errlen, "%s: %s", src, strerror(errno));
			return -1;
		}
		dfd = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0600);
		if (dfd < 0)
		{
			set_err(err, errlen, "%s: %s", dst, strerror(errno));
			close(sfd);
			return -1;
		}
		if (ioctl(dfd, FICLONE, sfd) == 0)
			cloned = 1;
		else
			unlink(dst);
		close(dfd);
		close(sfd);
	}
#endif
	if (!cloned)
	{
		int			sfd = open(src, O_RDONLY);
		int			dfd;
		uint8_t    *buf = malloc(1 << 20);
		ssize_t		r;

		if (sfd < 0 || !buf)
		{
			set_err(err, errlen, "%s: %s", src, strerror(errno));
			free(buf);
			if (sfd >= 0)
				close(sfd);
			return -1;
		}
		dfd = open(dst, O_WRONLY | O_CREAT | O_EXCL, 0600);
		if (dfd < 0)
		{
			set_err(err, errlen, "%s: %s", dst, strerror(errno));
			free(buf);
			close(sfd);
			return -1;
		}
		while ((r = read(sfd, buf, 1 << 20)) > 0)
		{
			ssize_t		off = 0;

			while (off < r)
			{
				ssize_t		w = write(dfd, buf + off, (size_t) (r - off));

				if (w <= 0)
				{
					set_err(err, errlen, "%s: %s", dst, strerror(errno));
					free(buf);
					close(dfd);
					close(sfd);
					unlink(dst);
					return -1;
				}
				off += w;
			}
		}
		full_fsync(dfd);
		close(dfd);
		close(sfd);
		free(buf);
	}
	if (out_was_cow)
		*out_was_cow = cloned;
	if (target && target[0])
		return vmtr_set_head(dst, target, NULL, err, errlen);
	return 0;
}

int
vmtr_import_raw(const char *raw_path, const char *vmtr_path, char *err, size_t errlen)
{
	struct stat st;
	int			rfd = open(raw_path, O_RDONLY);
	uint8_t		buf[VMTR_BLCKSZ];
	uint8_t		zeros[VMTR_BLCKSZ];

	if (rfd < 0 || fstat(rfd, &st) < 0)
	{
		set_err(err, errlen, "%s: %s", raw_path, strerror(errno));
		if (rfd >= 0)
			close(rfd);
		return -1;
	}
	if (vmtr_create(vmtr_path, (uint64_t) st.st_size, err, errlen) < 0)
	{
		close(rfd);
		return -1;
	}
	VmtrStore  *s = vmtr_open(vmtr_path, 0, err, errlen);

	if (!s)
	{
		close(rfd);
		return -1;
	}
	memset(zeros, 0, sizeof(zeros));
	uint64_t	off = 0;
	ssize_t		r;

	while ((r = read(rfd, buf, VMTR_BLCKSZ)) > 0)
	{
		if ((size_t) r < VMTR_BLCKSZ)
			memset(buf + r, 0, VMTR_BLCKSZ - (size_t) r);
		if (memcmp(buf, zeros, VMTR_BLCKSZ) != 0)
		{
			if (vmtr_write(s, off, buf, VMTR_BLCKSZ) < 0)
			{
				set_err(err, errlen, "write error at offset %" PRIu64, off);
				vmtr_close(s);
				close(rfd);
				return -1;
			}
		}
		off += VMTR_BLCKSZ;
	}
	close(rfd);
	int			rc = vmtr_commit(s, "imported", NULL, 0, NULL, err, errlen);

	vmtr_close(s);
	return rc;
}

int
vmtr_export_raw(const char *vmtr_path, const char *raw_path,
				const char *target, char *err, size_t errlen)
{
	VmtrStore  *s = vmtr_open(vmtr_path, 1, err, errlen);

	if (!s)
		return -1;
	if (target && target[0])
	{
		size_t		len = 0;
		VmtrRootEnt *ents = (VmtrRootEnt *) read_stream(s->fd, s->head.root_list, s->head.file_hwm, &len);
		int			idx = (len == (size_t) s->head.nroots * sizeof(VmtrRootEnt))
			? find_root_ent(ents, s->head.nroots, target) : -1;

		if (idx < 0)
		{
			free(ents);
			vmtr_close(s);
			set_err(err, errlen, "root \"%s\" not found", target);
			return -1;
		}
		uint8_t		rbuf[VMTR_BLCKSZ];
		VmtrRoot   *r = (VmtrRoot *) rbuf;

		if (pread_blk(s->fd, ents[idx].blk, rbuf) < 0 || !vmtr_valid(rbuf, VMTR_KIND_ROOT))
		{
			free(ents);
			vmtr_close(s);
			set_err(err, errlen, "corrupt root");
			return -1;
		}
		free(ents);
		memset(s->map, 0, s->disk_blocks * sizeof(uint32_t));
		if (load_dir_into_store(s, r->dir_blk) < 0)
		{
			vmtr_close(s);
			set_err(err, errlen, "corrupt dir/map");
			return -1;
		}
	}

	int			ofd = open(raw_path, O_WRONLY | O_CREAT | O_EXCL, 0600);

	if (ofd < 0)
	{
		set_err(err, errlen, "%s: %s", raw_path, strerror(errno));
		vmtr_close(s);
		return -1;
	}
	if (ftruncate(ofd, (off_t) vmtr_disk_bytes(s)) < 0)
	{
		set_err(err, errlen, "%s: %s", raw_path, strerror(errno));
		close(ofd);
		vmtr_close(s);
		return -1;
	}
	uint8_t		buf[VMTR_BLCKSZ];

	for (uint64_t b = 0; b < s->disk_blocks; b++)
	{
		if (s->map[b] == 0)
			continue;
		if (pread_blk(s->fd, s->map[b], buf) < 0 ||
			pwrite(ofd, buf, VMTR_BLCKSZ, (off_t) (b * VMTR_BLCKSZ)) != VMTR_BLCKSZ)
		{
			set_err(err, errlen, "%s: write failed", raw_path);
			close(ofd);
			vmtr_close(s);
			return -1;
		}
	}
	full_fsync(ofd);
	close(ofd);
	vmtr_close(s);
	return 0;
}
