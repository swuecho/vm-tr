/*
 * vmtr_format.h — on-disk format for single-file copy-on-write VM disks (.vmtr).
 *
 * Adapted from pgtr-file's format.h:
 *   - All blocks are 8 KB (VMTR_BLCKSZ), addressed by 32-bit block numbers (up to 32 TB).
 *   - Blocks 0 and 1 are alternating header slots; the valid slot with higher seq wins.
 *   - Each committed root is immutable and points to:
 *       * a 1-level or 2-level directory (VmtrDir -> VmtrMap -> 8 KB disk pages)
 *       * an optional state stream (saved VZVirtualMachine RAM/device state blob)
 *   - Nothing referenced by any kept root is ever overwritten.
 */
#ifndef VMTR_FORMAT_H
#define VMTR_FORMAT_H

#include <stddef.h>
#include <stdint.h>

#define VMTR_BLCKSZ		8192u
#define VMTR_MAGIC		0x52544D56u	/* "VMTR" little-endian */
#define VMTR_VERSION	1u

enum
{
	VMTR_KIND_HEAD = 1,
	VMTR_KIND_ROOT = 2,
	VMTR_KIND_DIR = 3,
	VMTR_KIND_MAP = 4,
	VMTR_KIND_STREAM = 5,
};

typedef struct VmtrBlockHeader
{
	uint32_t	kind;
	uint32_t	crc;			/* CRC-32C of this block with crc = 0 */
	uint64_t	gen;			/* generation that wrote this block */
} VmtrBlockHeader;

typedef struct VmtrHead
{
	VmtrBlockHeader h;
	uint32_t	magic;
	uint32_t	version;
	uint32_t	blcksz;
	uint32_t	pad;
	uint64_t	seq;
	uint32_t	head_root;		/* active root block */
	uint32_t	top_root;		/* newest root block */
	uint32_t	file_hwm;		/* blocks in use; anything >= file_hwm is unused */
	uint32_t	root_list;		/* stream of VmtrRootEnt (newest first) */
	uint32_t	nroots;
	uint32_t	pad2;
	uint64_t	last_gen;		/* highest generation ever committed */
	uint64_t	disk_blocks;	/* virtual disk size in 8 KB blocks */
} VmtrHead;

#define VMTR_ROOT_MARK		0x1u
#define VMTR_ROOT_HAS_STATE	0x2u
#define VMTR_ROOT_AUTOSAVE	0x4u	/* saved by a flush, not by a stop or a mark */

typedef struct VmtrRoot
{
	VmtrBlockHeader h;			/* h.gen is this root's generation */
	uint32_t	prev_root;		/* parent root block (0 for root 1) */
	uint32_t	flags;			/* VMTR_ROOT_* */
	uint64_t	time_us;		/* Unix time in microseconds */
	uint64_t	disk_blocks;	/* virtual disk size in 8 KB blocks */
	uint64_t	live_blocks;	/* non-zero mapped 8 KB disk blocks */
	uint32_t	dir_blk;		/* root VmtrDir block (0 if disk is all zeros) */
	uint32_t	state_stream;	/* optional VmtrStream chain holding VM RAM state */
	uint64_t	state_size;		/* byte size of saved VM RAM state (0 if none) */
	char		name[64];		/* optional mark name, NUL-terminated */
} VmtrRoot;

typedef struct VmtrRootEnt
{
	uint32_t	blk;
	uint32_t	prev;
	uint64_t	gen;
	uint64_t	time_us;
	uint64_t	live_blocks;
	uint32_t	flags;
	uint32_t	pad;
	char		name[64];
} VmtrRootEnt;

#define VMTR_MAP_ENTRIES	((VMTR_BLCKSZ - sizeof(VmtrBlockHeader)) / sizeof(uint32_t))	/* 2044 */

typedef struct VmtrMap
{
	VmtrBlockHeader h;
	uint32_t	ptr[VMTR_MAP_ENTRIES];	/* 0 = sparse zero page */
} VmtrMap;

#define VMTR_DIR_ENTRIES	((VMTR_BLCKSZ - sizeof(VmtrBlockHeader) - 8) / sizeof(uint32_t))	/* 2042 */

typedef struct VmtrDir
{
	VmtrBlockHeader h;
	uint32_t	count;
	uint32_t	level;			/* 0 = direct -> VmtrMap; 1 = indirect -> VmtrDir(level 0) */
	uint32_t	ptr[VMTR_DIR_ENTRIES];
} VmtrDir;

#define VMTR_STREAM_DATA	(VMTR_BLCKSZ - sizeof(VmtrBlockHeader) - 8)

typedef struct VmtrStream
{
	VmtrBlockHeader h;
	uint32_t	next;
	uint32_t	used;
	uint8_t		data[VMTR_STREAM_DATA];
} VmtrStream;

_Static_assert(sizeof(VmtrHead) <= VMTR_BLCKSZ, "head fits in block");
_Static_assert(sizeof(VmtrRoot) <= VMTR_BLCKSZ, "root fits in block");
_Static_assert(sizeof(VmtrMap) == VMTR_BLCKSZ, "map is one block");
_Static_assert(sizeof(VmtrDir) == VMTR_BLCKSZ, "dir is one block");
_Static_assert(sizeof(VmtrStream) == VMTR_BLCKSZ, "stream is one block");

static inline uint64_t
vmtr_offset(uint32_t blk)
{
	return (uint64_t) blk * VMTR_BLCKSZ;
}

#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#elif defined(__SSE4_2__)
#include <nmmintrin.h>
#endif

static inline uint32_t
vmtr_crc32c(const void *data, size_t len)
{
	const uint8_t *p = (const uint8_t *) data;
	uint32_t	crc = 0xFFFFFFFFu;

#if defined(__ARM_FEATURE_CRC32)
	while (len >= 8)
	{
		uint64_t	v;

		__builtin_memcpy(&v, p, sizeof(v));
		crc = __crc32cd(crc, v);
		p += 8;
		len -= 8;
	}
	while (len--)
		crc = __crc32cb(crc, *p++);
	return crc ^ 0xFFFFFFFFu;
#elif defined(__SSE4_2__)
#if defined(__x86_64__) || defined(_M_X64)
	while (len >= 8)
	{
		uint64_t	v;

		__builtin_memcpy(&v, p, sizeof(v));
		crc = (uint32_t) _mm_crc32_u64(crc, v);
		p += 8;
		len -= 8;
	}
#endif
	while (len--)
		crc = _mm_crc32_u8(crc, *p++);
	return crc ^ 0xFFFFFFFFu;
#else
	static uint32_t table[256];
	static int	ready;

	if (!ready)
	{
		for (uint32_t i = 0; i < 256; i++)
		{
			uint32_t	c = i;

			for (int j = 0; j < 8; j++)
				c = (c >> 1) ^ (c & 1 ? 0x82F63B78u : 0);
			table[i] = c;
		}
		ready = 1;
	}
	while (len--)
		crc = table[(crc ^ *p++) & 0xFF] ^ (crc >> 8);
	return crc ^ 0xFFFFFFFFu;
#endif
}

static inline void
vmtr_seal(void *blk, uint32_t kind, uint64_t gen)
{
	VmtrBlockHeader *h = (VmtrBlockHeader *) blk;

	h->kind = kind;
	h->crc = 0;
	h->gen = gen;
	h->crc = vmtr_crc32c(blk, VMTR_BLCKSZ);
}

static inline int
vmtr_valid(const void *blk, uint32_t kind)
{
	const VmtrBlockHeader *h = (const VmtrBlockHeader *) blk;
	uint8_t		tmp[VMTR_BLCKSZ];
	uint32_t	want = h->crc;

	if (h->kind != kind)
		return 0;
	__builtin_memcpy(tmp, blk, VMTR_BLCKSZ);
	((VmtrBlockHeader *) tmp)->crc = 0;
	return vmtr_crc32c(tmp, VMTR_BLCKSZ) == want;
}

#endif /* VMTR_FORMAT_H */
