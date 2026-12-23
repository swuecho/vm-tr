/*
 * vmtr_store.h — thread-safe single-file CoW block store for vm-tr.
 */
#ifndef VMTR_STORE_H
#define VMTR_STORE_H

#include <stddef.h>
#include <stdint.h>
#include "vmtr_format.h"

typedef struct VmtrStore VmtrStore;

/* Create a new empty sparse .vmtr file of `disk_bytes` (rounded up to 8 KB). */
int			vmtr_create(const char *path, uint64_t disk_bytes, char *err, size_t errlen);

/* Open an existing .vmtr file (read_only = 0 takes exclusive lock; 1 takes shared). */
VmtrStore  *vmtr_open(const char *path, int read_only, char *err, size_t errlen);
void		vmtr_close(VmtrStore *s);

/* Disk geometry and current metadata. */
uint64_t	vmtr_disk_bytes(const VmtrStore *s);
uint64_t	vmtr_head_gen(const VmtrStore *s);
uint32_t	vmtr_nroots(const VmtrStore *s);

/* Thread-safe byte-addressed CoW block I/O (used by NBD server). */
int			vmtr_read(VmtrStore *s, uint64_t offset, void *buf, size_t len);
int			vmtr_write(VmtrStore *s, uint64_t offset, const void *buf, size_t len);
int			vmtr_trim(VmtrStore *s, uint64_t offset, size_t len);
int			vmtr_zero(VmtrStore *s, uint64_t offset, size_t len);

/*
 * Make all completed writes durable: saves the block map in an autosave root, which the next flush,
 * autosave or commit of this store replaces.
 */
int			vmtr_flush(VmtrStore *s);

/*
 * The same without waiting for the drive, for writes no flush has followed: a crash of the process
 * loses nothing saved, a power cut may lose the last saves but leaves a consistent disk.
 */
int			vmtr_autosave(VmtrStore *s, char *err, size_t errlen);

/* Writes and trims so far: tells whether the disk is busy. */
uint64_t	vmtr_write_count(VmtrStore *s);

/*
 * Commit an immutable root for all current dirty writes (optionally named `mark`
 * and optionally attaching a saved VM RAM state blob `state_buf[0..state_len)`).
 * Returns 0 on success and sets *out_gen (if non-NULL).
 */
int			vmtr_commit(VmtrStore *s, const char *mark,
						const void *state_buf, size_t state_len,
						uint64_t *out_gen, char *err, size_t errlen);

/* Read the optional saved VM state blob from the current head root (malloc'd). */
int			vmtr_read_head_state(VmtrStore *s, uint8_t **out_buf, size_t *out_len,
								 char *err, size_t errlen);

/* Offline / CLI operations. */
int			vmtr_list_roots(const char *path, VmtrRootEnt **out_ents,
							uint32_t *out_nroots, uint32_t *out_head_blk,
							char *err, size_t errlen);
int			vmtr_set_head(const char *path, const char *target,
						  uint64_t *out_gen, char *err, size_t errlen);
int			vmtr_drop(const char *path, const char *target,
					  char *err, size_t errlen);
int			vmtr_gc(const char *path, uint64_t *out_freed_blocks,
					char *err, size_t errlen);

typedef struct VmtrFsckResult
{
	uint32_t	nroots;
	uint32_t	total_blocks;
	uint32_t	used_blocks;
	uint32_t	free_blocks;
	uint32_t	problems;
} VmtrFsckResult;

int			vmtr_fsck(const char *path, VmtrFsckResult *out, char *err, size_t errlen);

/* Instant copy-on-write clone (clonefile on macOS, FICLONE on Linux) + optional set-head. */
int			vmtr_branch(const char *src, const char *dst, const char *target,
						int *out_was_cow, char *err, size_t errlen);

/* Import/export raw disk images. */
int			vmtr_import_raw(const char *raw_path, const char *vmtr_path,
							char *err, size_t errlen);
int			vmtr_export_raw(const char *vmtr_path, const char *raw_path,
							const char *target, char *err, size_t errlen);

#endif /* VMTR_STORE_H */
