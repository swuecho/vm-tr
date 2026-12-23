/*
 * test_vmtr.c — unit & integration tests for vmtr_store and vmtr_nbd.
 */
#include <assert.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>

#include "vmtr_nbd.h"
#include "vmtr_store.h"

static void
put_be16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t) (v >> 8);
	p[1] = (uint8_t) v;
}

static void
put_be32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t) (v >> 24);
	p[1] = (uint8_t) (v >> 16);
	p[2] = (uint8_t) (v >> 8);
	p[3] = (uint8_t) v;
}

static void
put_be64(uint8_t *p, uint64_t v)
{
	put_be32(p, (uint32_t) (v >> 32));
	put_be32(p + 4, (uint32_t) v);
}

static uint32_t
get_be32(const uint8_t *p)
{
	return ((uint32_t) p[0] << 24) | ((uint32_t) p[1] << 16) |
		((uint32_t) p[2] << 8) | p[3];
}

static uint64_t
get_be64(const uint8_t *p)
{
	return ((uint64_t) get_be32(p) << 32) | get_be32(p + 4);
}

static void
read_all(int fd, void *buf, size_t n)
{
	uint8_t    *p = buf;

	while (n > 0)
	{
		ssize_t		r = read(fd, p, n);

		assert(r > 0);
		p += r;
		n -= (size_t) r;
	}
}

static void
write_all(int fd, const void *buf, size_t n)
{
	const uint8_t *p = buf;

	while (n > 0)
	{
		ssize_t		w = write(fd, p, n);

		assert(w > 0);
		p += w;
		n -= (size_t) w;
	}
}

typedef struct NbdArg
{
	VmtrStore  *store;
	int			fd;
} NbdArg;

static void *
nbd_thread(void *arg)
{
	NbdArg	   *a = arg;
	int			rc = vmtr_nbd_serve(a->store, a->fd);

	assert(rc == 0);
	close(a->fd);
	return NULL;
}

static void
test_cow_and_gc(void)
{
	const char *path = "/tmp/test_vmtr_cow.vmtr";
	const char *branch_path = "/tmp/test_vmtr_branch.vmtr";
	char		err[256];
	uint64_t	gen = 0;

	unlink(path);
	unlink(branch_path);

	/* 1. Create 16 MB sparse disk */
	assert(vmtr_create(path, 16 * 1024 * 1024, err, sizeof(err)) == 0);

	VmtrStore  *s = vmtr_open(path, 0, err, sizeof(err));

	assert(s != NULL);
	assert(vmtr_disk_bytes(s) == 16 * 1024 * 1024);

	/* 2. Write unaligned + full blocks, commit mark "v1" with RAM state blob */
	const char *msg1 = "hello-from-v1";
	const char *state1 = "FAKE-VZ-RAM-STATE-BLOB-12345";

	assert(vmtr_write(s, 512, msg1, strlen(msg1) + 1) == 0);
	assert(vmtr_commit(s, "v1", state1, strlen(state1), &gen, err, sizeof(err)) == 0);
	assert(gen == 2);

	/* Verify saved state reads back identically */
	uint8_t    *st_buf = NULL;
	size_t		st_len = 0;

	assert(vmtr_read_head_state(s, &st_buf, &st_len, err, sizeof(err)) == 0);
	assert(st_len == strlen(state1) && memcmp(st_buf, state1, st_len) == 0);
	free(st_buf);

	/* 3. Overwrite same sector in generation 3, commit mark "v2" */
	const char *msg2 = "overwritten-in-v2";

	assert(vmtr_write(s, 512, msg2, strlen(msg2) + 1) == 0);
	assert(vmtr_commit(s, "v2", NULL, 0, &gen, err, sizeof(err)) == 0);
	assert(gen == 3);
	vmtr_close(s);

	/* 4. Branch to v1 and verify CoW isolation */
	int			was_cow = 0;

	assert(vmtr_branch(path, branch_path, "v1", &was_cow, err, sizeof(err)) == 0);

	VmtrStore  *sb = vmtr_open(branch_path, 1, err, sizeof(err));

	assert(sb != NULL);
	char		rbuf[64] = {0};

	assert(vmtr_read(sb, 512, rbuf, sizeof(rbuf)) == 0);
	assert(strcmp(rbuf, msg1) == 0);
	vmtr_close(sb);

	/* Original still has v2 */
	s = vmtr_open(path, 1, err, sizeof(err));
	assert(s != NULL);
	assert(vmtr_read(s, 512, rbuf, sizeof(rbuf)) == 0);
	assert(strcmp(rbuf, msg2) == 0);
	vmtr_close(s);

	/* 5. Drop v1 on original, run fsck, verify 0 problems */
	assert(vmtr_drop(path, "v1", err, sizeof(err)) == 0);
	VmtrFsckResult fres;

	assert(vmtr_fsck(path, &fres, err, sizeof(err)) == 0);
	assert(fres.problems == 0);
	assert(fres.nroots == 2);

	unlink(path);
	unlink(branch_path);
	printf("PASS: test_cow_and_gc (was_cow=%d)\n", was_cow);
}

static void
test_nbd_loopback(void)
{
	const char *path = "/tmp/test_vmtr_nbd.vmtr";
	char		err[256];
	int			sv[2];

	unlink(path);
	assert(vmtr_create(path, 4 * 1024 * 1024, err, sizeof(err)) == 0);
	VmtrStore  *s = vmtr_open(path, 0, err, sizeof(err));

	assert(s != NULL);
	assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);

	NbdArg		arg = {.store = s, .fd = sv[1]};
	pthread_t	tid;

	assert(pthread_create(&tid, NULL, nbd_thread, &arg) == 0);

	/* NBD fixed-newstyle handshake */
	uint8_t		hello[18];

	read_all(sv[0], hello, sizeof(hello));
	assert(get_be64(hello) == 0x4e42444d41474943ULL);
	assert(get_be64(hello + 8) == 0x49484156454f5054ULL);

	uint8_t		cflags[4];

	put_be32(cflags, 3u);
	write_all(sv[0], cflags, 4);

	/* Send NBD_OPT_GO (7) with empty export name (4B name len = 0, 2B info count = 0) */
	uint8_t		opt_go[22];

	put_be64(opt_go, 0x49484156454f5054ULL);
	put_be32(opt_go + 8, 7u);
	put_be32(opt_go + 12, 6u);
	put_be32(opt_go + 16, 0u);
	put_be16(opt_go + 20, 0u);
	write_all(sv[0], opt_go, sizeof(opt_go));

	/* Read option replies until NBD_REP_ACK (1) */
	for (;;)
	{
		uint8_t		rhdr[20];

		read_all(sv[0], rhdr, sizeof(rhdr));
		uint32_t	rtype = get_be32(rhdr + 12);
		uint32_t	rlen = get_be32(rhdr + 16);

		if (rlen > 0)
		{
			uint8_t		skip[64];

			assert(rlen <= sizeof(skip));
			read_all(sv[0], skip, rlen);
		}
		if (rtype == 1u)
			break;
		assert(rtype == 3u);	/* NBD_REP_INFO */
	}

	/* NBD_CMD_WRITE 8192 bytes at offset 8192 */
	uint8_t		wdata[8192];
	uint8_t		rdata[8192];
	uint8_t		req[28],
				rep[16];

	memset(wdata, 0xAB, sizeof(wdata));
	put_be32(req, 0x25609513u);
	put_be16(req + 4, 0);
	put_be16(req + 6, 1u);		/* WRITE */
	put_be64(req + 8, 1001u);
	put_be64(req + 16, 8192u);
	put_be32(req + 24, 8192u);
	write_all(sv[0], req, sizeof(req));
	write_all(sv[0], wdata, sizeof(wdata));
	read_all(sv[0], rep, sizeof(rep));
	assert(get_be32(rep) == 0x67446698u && get_be32(rep + 4) == 0 && get_be64(rep + 8) == 1001u);

	/* NBD_CMD_FLUSH */
	put_be16(req + 6, 3u);
	put_be64(req + 8, 1002u);
	put_be64(req + 16, 0);
	put_be32(req + 24, 0);
	write_all(sv[0], req, sizeof(req));
	read_all(sv[0], rep, sizeof(rep));
	assert(get_be32(rep + 4) == 0);

	/* NBD_CMD_READ back and compare */
	put_be16(req + 6, 0u);
	put_be64(req + 8, 1003u);
	put_be64(req + 16, 8192u);
	put_be32(req + 24, 8192u);
	write_all(sv[0], req, sizeof(req));
	read_all(sv[0], rep, sizeof(rep));
	assert(get_be32(rep + 4) == 0);
	read_all(sv[0], rdata, sizeof(rdata));
	assert(memcmp(rdata, wdata, sizeof(wdata)) == 0);

	/* NBD_CMD_TRIM then NBD_CMD_READ must return zeros */
	put_be16(req + 6, 4u);
	put_be64(req + 8, 1004u);
	put_be64(req + 16, 8192u);
	put_be32(req + 24, 8192u);
	write_all(sv[0], req, sizeof(req));
	read_all(sv[0], rep, sizeof(rep));
	assert(get_be32(rep + 4) == 0);

	put_be16(req + 6, 0u);
	put_be64(req + 8, 1005u);
	write_all(sv[0], req, sizeof(req));
	read_all(sv[0], rep, sizeof(rep));
	read_all(sv[0], rdata, sizeof(rdata));
	for (size_t i = 0; i < sizeof(rdata); i++)
		assert(rdata[i] == 0);

	/* NBD_CMD_DISC */
	put_be16(req + 6, 2u);
	put_be64(req + 8, 1006u);
	put_be64(req + 16, 0);
	put_be32(req + 24, 0);
	write_all(sv[0], req, sizeof(req));

	close(sv[0]);
	pthread_join(tid, NULL);
	vmtr_close(s);
	unlink(path);
	printf("PASS: test_nbd_loopback\n");
}

static void
corrupt_byte(const char *path, off_t off)
{
	int			fd = open(path, O_RDWR);
	uint8_t		b;

	assert(fd >= 0 && pread(fd, &b, 1, off) == 1);
	b ^= 1;
	assert(pwrite(fd, &b, 1, off) == 1);
	close(fd);
}

static VmtrHead
newest_head(const char *path, int *slot)
{
	int			fd = open(path, O_RDONLY);
	VmtrHead	h[2];

	assert(fd >= 0);
	for (int i = 0; i < 2; i++)
		assert(pread(fd, &h[i], sizeof(h[i]), i * 8192) == (ssize_t) sizeof(h[i]));
	close(fd);
	*slot = h[1].seq > h[0].seq;
	return h[*slot];
}

#define CRASH_BLKS	256				/* 2 MB disk */
#define CRASH_MARKS	6

/* Closing without a commit is what a killed process leaves behind. */
static void
test_flush_survives_crash(void)
{
	const char *path = "/tmp/test_vmtr_crash.vmtr";
	static uint8_t disk[CRASH_BLKS * 8192], saved[CRASH_BLKS * 8192], before[CRASH_BLKS * 8192],
				got[CRASH_BLKS * 8192], marks[CRASH_MARKS][CRASH_BLKS * 8192];
	uint8_t		buf[3 * 8192];
	char		err[256],
				name[16];
	int			nmarks = 0;

	unlink(path);
	assert(vmtr_create(path, sizeof(disk), err, sizeof(err)) == 0);
	VmtrStore  *s = vmtr_open(path, 0, err, sizeof(err));

	assert(s != NULL);
	srandom(7);
	for (int step = 1; step <= 6000; step++)
	{
		size_t		len = 1 + (size_t) random() % sizeof(buf);
		size_t		off = (size_t) random() % (sizeof(disk) - len);
		int			what = (int) (random() % 100);

		if (what < 70)
		{
			memset(buf, (int) (random() % 255) + 1, len);
			assert(vmtr_write(s, off, buf, len) == 0);
			memcpy(disk + off, buf, len);
		}
		else if (what < 85)
		{
			assert(vmtr_zero(s, off, len) == 0);
			memset(disk + off, 0, len);
		}
		else
		{
			memcpy(before, saved, sizeof(disk));
			memcpy(saved, disk, sizeof(disk));
			if (what < 92)
				assert(vmtr_flush(s) == 0);
			else
				assert(vmtr_autosave(s, err, sizeof(err)) == 0);
		}
		if (step % 900 == 0 && nmarks < CRASH_MARKS)
		{
			snprintf(name, sizeof(name), "m%d", nmarks);
			assert(vmtr_commit(s, name, NULL, 0, NULL, err, sizeof(err)) == 0);
			memcpy(marks[nmarks++], disk, sizeof(disk));
			memcpy(before, saved, sizeof(disk));
			memcpy(saved, disk, sizeof(disk));
		}
		if (step % 200 == 100)
		{
			VmtrFsckResult f;

			vmtr_close(s);
			assert(vmtr_fsck(path, &f, err, sizeof(err)) == 0 && f.problems == 0);
			s = vmtr_open(path, 0, err, sizeof(err));
			assert(s != NULL && vmtr_read(s, 0, got, sizeof(got)) == 0);
			assert(memcmp(got, saved, sizeof(got)) == 0);
			memcpy(disk, saved, sizeof(disk));
		}
	}

	/* Every mark is as it was, however often blocks were reused since. */
	vmtr_close(s);
	for (int i = 0; i < nmarks; i++)
	{
		const char *b = "/tmp/test_vmtr_crash_mark.vmtr";

		snprintf(name, sizeof(name), "m%d", i);
		unlink(b);
		assert(vmtr_branch(path, b, name, NULL, err, sizeof(err)) == 0);
		s = vmtr_open(b, 1, err, sizeof(err));
		assert(s != NULL && vmtr_read(s, 0, got, sizeof(got)) == 0);
		assert(memcmp(got, marks[i], sizeof(got)) == 0);
		vmtr_close(s);
		unlink(b);
	}

	/* A torn header write leaves the save before it, whole. */
	s = vmtr_open(path, 0, err, sizeof(err));
	for (int i = 0; i < 50; i++)
	{
		memset(buf, i + 1, 8192);
		assert(vmtr_write(s, (uint64_t) (i % 5) * 8192, buf, 8192) == 0);
		memcpy(before, saved, sizeof(disk));
		assert(vmtr_flush(s) == 0);
		assert(vmtr_read(s, 0, saved, sizeof(saved)) == 0);
	}
	assert(vmtr_write(s, 0, buf, 8192) == 0);	/* must not touch either save */
	vmtr_close(s);
	int			slot;

	(void) newest_head(path, &slot);
	corrupt_byte(path, slot * 8192 + 40);
	s = vmtr_open(path, 0, err, sizeof(err));
	assert(s != NULL && vmtr_read(s, 0, got, sizeof(got)) == 0);
	assert(memcmp(got, before, sizeof(got)) == 0);
	vmtr_close(s);
	unlink(path);
	printf("PASS: test_flush_survives_crash\n");
}

static void
test_autosaves_reuse_space(void)
{
	const char *path = "/tmp/test_vmtr_reuse.vmtr";
	char		err[256];
	uint8_t		buf[8192];
	int			slot;

	unlink(path);
	assert(vmtr_create(path, 16 * 1024 * 1024, err, sizeof(err)) == 0);
	VmtrStore  *s = vmtr_open(path, 0, err, sizeof(err));

	assert(s != NULL);
	for (int i = 0; i < 1500; i++)
	{
		memset(buf, i, sizeof(buf));
		assert(vmtr_write(s, (uint64_t) (i % 10) * 8192, buf, sizeof(buf)) == 0);
		assert(vmtr_autosave(s, err, sizeof(err)) == 0);
	}
	assert(vmtr_nroots(s) == 2);
	assert(newest_head(path, &slot).file_hwm < 60);
	assert(vmtr_commit(s, "end", NULL, 0, NULL, err, sizeof(err)) == 0);
	assert(vmtr_nroots(s) == 2);	/* the autosave root is gone */
	vmtr_close(s);
	unlink(path);
	printf("PASS: test_autosaves_reuse_space\n");
}

static void
test_gc_keeps_damaged_file(void)
{
	const char *path = "/tmp/test_vmtr_damaged.vmtr";
	char		err[256];
	uint8_t		buf[8192];
	struct stat a,
				b;
	int			slot;

	unlink(path);
	assert(vmtr_create(path, 16 * 1024 * 1024, err, sizeof(err)) == 0);
	VmtrStore  *s = vmtr_open(path, 0, err, sizeof(err));

	assert(s != NULL);
	for (int i = 0; i < 200; i++)
	{
		memset(buf, i + 1, sizeof(buf));
		assert(vmtr_write(s, (uint64_t) i * 8192, buf, sizeof(buf)) == 0);
	}
	assert(vmtr_commit(s, "good", NULL, 0, NULL, err, sizeof(err)) == 0);
	vmtr_close(s);

	VmtrHead	h = newest_head(path, &slot);
	uint32_t	damaged[2] = {h.root_list, h.head_root};

	assert(stat(path, &a) == 0);
	for (int i = 0; i < 2; i++)
	{
		corrupt_byte(path, (off_t) damaged[i] * 8192 + 100);
		assert(vmtr_gc(path, NULL, err, sizeof(err)) != 0);
		assert(stat(path, &b) == 0 && b.st_size == a.st_size && b.st_blocks == a.st_blocks);
		corrupt_byte(path, (off_t) damaged[i] * 8192 + 100);
	}
	assert(vmtr_gc(path, NULL, err, sizeof(err)) == 0);
	s = vmtr_open(path, 1, err, sizeof(err));
	assert(s != NULL && vmtr_read(s, 199 * 8192, buf, sizeof(buf)) == 0 && buf[0] == 200);
	vmtr_close(s);
	unlink(path);
	printf("PASS: test_gc_keeps_damaged_file\n");
}

static void
test_out_of_range(void)
{
	const char *path = "/tmp/test_vmtr_range.vmtr";
	const uint64_t size = 1024 * 1024;
	const uint64_t bad[] = {UINT64_MAX - 4095, UINT64_MAX, size - 4095, size, size + 8192};
	char		err[256];
	uint8_t		buf[4096] = {1};

	unlink(path);
	assert(vmtr_create(path, size, err, sizeof(err)) == 0);
	VmtrStore  *s = vmtr_open(path, 0, err, sizeof(err));

	assert(s != NULL);
	for (size_t i = 0; i < sizeof(bad) / sizeof(bad[0]); i++)
	{
		assert(vmtr_read(s, bad[i], buf, sizeof(buf)) < 0);
		assert(vmtr_write(s, bad[i], buf, sizeof(buf)) < 0);
		assert(vmtr_trim(s, bad[i], sizeof(buf)) < 0);
		assert(vmtr_zero(s, bad[i], sizeof(buf)) < 0);
	}
	assert(vmtr_write(s, size - 4096, buf, sizeof(buf)) == 0);
	vmtr_close(s);
	unlink(path);
	printf("PASS: test_out_of_range\n");
}

int
main(void)
{
	test_cow_and_gc();
	test_out_of_range();
	test_gc_keeps_damaged_file();
	test_autosaves_reuse_space();
	test_flush_survives_crash();
	test_nbd_loopback();
	printf("ALL CVMtr TESTS PASSED!\n");
	return 0;
}
