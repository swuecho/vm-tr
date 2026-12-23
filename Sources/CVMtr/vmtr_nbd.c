/*
 * vmtr_nbd.c — NBD (Network Block Device) fixed-newstyle server backed by VmtrStore.
 *
 * Implements the standard NBD protocol (fixed-newstyle handshake + simple reply
 * transmission phase: READ, WRITE, FLUSH, TRIM, WRITE_ZEROES, DISC).
 */
#include <arpa/inet.h>
#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "vmtr_nbd.h"

#define NBD_MAGIC				0x4e42444d41474943ULL	/* "NBDMAGIC" */
#define NBD_OPT_MAGIC			0x49484156454f5054ULL	/* "IHAVEOPT" */
#define NBD_REP_MAGIC			0x0003e889045565a9ULL
#define NBD_REQUEST_MAGIC		0x25609513u
#define NBD_SIMPLE_REPLY_MAGIC	0x67446698u

#define NBD_FLAG_FIXED_NEWSTYLE	(1u << 0)
#define NBD_FLAG_NO_ZEROES		(1u << 1)
#define NBD_FLAG_C_NO_ZEROES	(1u << 1)

#define NBD_FLAG_HAS_FLAGS		(1u << 0)
#define NBD_FLAG_SEND_FLUSH		(1u << 2)
#define NBD_FLAG_SEND_TRIM		(1u << 5)
#define NBD_FLAG_SEND_WRITE_ZEROES (1u << 6)

#define NBD_OPT_EXPORT_NAME		1u
#define NBD_OPT_ABORT			2u
#define NBD_OPT_INFO			6u
#define NBD_OPT_GO				7u

#define NBD_REP_ACK				1u
#define NBD_REP_INFO			3u
#define NBD_REP_ERR_UNSUP		0x80000001u

#define NBD_INFO_EXPORT			0u
#define NBD_INFO_BLOCK_SIZE		3u

#define NBD_CMD_READ			0u
#define NBD_CMD_WRITE			1u
#define NBD_CMD_DISC			2u
#define NBD_CMD_FLUSH			3u
#define NBD_CMD_TRIM			4u
#define NBD_CMD_WRITE_ZEROES	6u

#define NBD_EIO					5u
#define NBD_EINVAL				22u

#define NBD_MAX_IO_LEN			(4u * 1024u * 1024u)

static uint16_t
get_be16(const uint8_t *p)
{
	return (uint16_t) (((uint16_t) p[0] << 8) | p[1]);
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

static int
read_exact(int fd, void *buf, size_t len)
{
	uint8_t    *p = (uint8_t *) buf;

	while (len > 0)
	{
		ssize_t		r = read(fd, p, len);

		if (r < 0)
		{
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (r == 0)
			return -1;
		p += r;
		len -= (size_t) r;
	}
	return 0;
}

static int
write_exact(int fd, const void *buf, size_t len)
{
	const uint8_t *p = (const uint8_t *) buf;

	while (len > 0)
	{
		ssize_t		w = write(fd, p, len);

		if (w < 0)
		{
			if (errno == EINTR)
				continue;
			return -1;
		}
		p += w;
		len -= (size_t) w;
	}
	return 0;
}

static int
send_opt_reply(int fd, uint32_t opt, uint32_t rep_type, const void *data, uint32_t len)
{
	uint8_t		hdr[20];

	put_be64(hdr, NBD_REP_MAGIC);
	put_be32(hdr + 8, opt);
	put_be32(hdr + 12, rep_type);
	put_be32(hdr + 16, len);
	if (write_exact(fd, hdr, sizeof(hdr)) < 0)
		return -1;
	if (len > 0 && write_exact(fd, data, len) < 0)
		return -1;
	return 0;
}

static int
nbd_handshake(VmtrStore *store, int fd)
{
	uint8_t		hello[18];
	uint8_t		cflags_buf[4];
	uint32_t	cflags;
	uint64_t	export_size = vmtr_disk_bytes(store);
	uint16_t	tflags = NBD_FLAG_HAS_FLAGS | NBD_FLAG_SEND_FLUSH |
		NBD_FLAG_SEND_TRIM | NBD_FLAG_SEND_WRITE_ZEROES;

	put_be64(hello, NBD_MAGIC);
	put_be64(hello + 8, NBD_OPT_MAGIC);
	put_be16(hello + 16, NBD_FLAG_FIXED_NEWSTYLE | NBD_FLAG_NO_ZEROES);
	if (write_exact(fd, hello, sizeof(hello)) < 0)
		return -1;
	if (read_exact(fd, cflags_buf, sizeof(cflags_buf)) < 0)
		return -1;
	cflags = get_be32(cflags_buf);

	for (;;)
	{
		uint8_t		ohdr[16];
		uint64_t	magic;
		uint32_t	opt,
					olen;

		if (read_exact(fd, ohdr, sizeof(ohdr)) < 0)
			return -1;
		magic = get_be64(ohdr);
		opt = get_be32(ohdr + 8);
		olen = get_be32(ohdr + 12);
		if (magic != NBD_OPT_MAGIC || olen > 65536)
			return -1;

		/* Drain option payload (export name, info requests, etc.). */
		if (olen > 0)
		{
			uint8_t    *tmp = malloc(olen);

			if (!tmp)
				return -1;
			if (read_exact(fd, tmp, olen) < 0)
			{
				free(tmp);
				return -1;
			}
			free(tmp);
		}

		if (opt == NBD_OPT_ABORT)
		{
			(void) send_opt_reply(fd, opt, NBD_REP_ACK, NULL, 0);
			return 1;			/* clean abort */
		}
		else if (opt == NBD_OPT_EXPORT_NAME)
		{
			uint8_t		rep[10 + 124];

			memset(rep, 0, sizeof(rep));
			put_be64(rep, export_size);
			put_be16(rep + 8, tflags);
			size_t		rlen = (cflags & NBD_FLAG_C_NO_ZEROES) ? 10 : sizeof(rep);

			if (write_exact(fd, rep, rlen) < 0)
				return -1;
			return 0;			/* enter transmission */
		}
		else if (opt == NBD_OPT_INFO || opt == NBD_OPT_GO)
		{
			uint8_t		exp_info[12];
			uint8_t		blk_info[14];

			put_be16(exp_info, NBD_INFO_EXPORT);
			put_be64(exp_info + 2, export_size);
			put_be16(exp_info + 10, tflags);
			if (send_opt_reply(fd, opt, NBD_REP_INFO, exp_info, sizeof(exp_info)) < 0)
				return -1;

			put_be16(blk_info, NBD_INFO_BLOCK_SIZE);
			put_be32(blk_info + 2, 512u);
			put_be32(blk_info + 6, VMTR_BLCKSZ);
			put_be32(blk_info + 10, NBD_MAX_IO_LEN);
			if (send_opt_reply(fd, opt, NBD_REP_INFO, blk_info, sizeof(blk_info)) < 0)
				return -1;

			if (send_opt_reply(fd, opt, NBD_REP_ACK, NULL, 0) < 0)
				return -1;
			if (opt == NBD_OPT_GO)
				return 0;		/* enter transmission */
		}
		else
		{
			if (send_opt_reply(fd, opt, NBD_REP_ERR_UNSUP, NULL, 0) < 0)
				return -1;
		}
	}
}

int
vmtr_nbd_serve(VmtrStore *store, int conn_fd)
{
	int			hs = nbd_handshake(store, conn_fd);
	uint8_t    *io_buf = NULL;
	size_t		io_cap = 0;
	int			rc = 0;

	if (hs < 0)
		return -1;
	if (hs > 0)
		return 0;

	for (;;)
	{
		uint8_t		req[28];
		uint8_t		rep[16];
		uint32_t	magic,
					len;
		uint16_t	type;
		uint64_t	offset;
		uint32_t	err_code = 0;

		if (read_exact(conn_fd, req, sizeof(req)) < 0)
			break;
		magic = get_be32(req);
		type = get_be16(req + 6);
		offset = get_be64(req + 16);
		len = get_be32(req + 24);
		if (magic != NBD_REQUEST_MAGIC)
		{
			rc = -1;
			break;
		}

		if (type == NBD_CMD_DISC)
		{
			(void) vmtr_flush(store);
			break;
		}

		if ((type == NBD_CMD_READ || type == NBD_CMD_WRITE) && len > NBD_MAX_IO_LEN)
		{
			rc = -1;
			break;
		}
		if ((type == NBD_CMD_READ || type == NBD_CMD_WRITE) && len > io_cap)
		{
			uint8_t    *nb = realloc(io_buf, len);

			if (!nb)
			{
				rc = -1;
				break;
			}
			io_buf = nb;
			io_cap = len;
		}

		switch (type)
		{
			case NBD_CMD_READ:
				if (vmtr_read(store, offset, io_buf, len) < 0)
					err_code = NBD_EIO;
				break;
			case NBD_CMD_WRITE:
				if (read_exact(conn_fd, io_buf, len) < 0)
				{
					rc = -1;
					goto done;
				}
				if (vmtr_write(store, offset, io_buf, len) < 0)
					err_code = NBD_EIO;
				break;
			case NBD_CMD_FLUSH:
				if (vmtr_flush(store) < 0)
					err_code = NBD_EIO;
				break;
			case NBD_CMD_WRITE_ZEROES:
				if (vmtr_zero(store, offset, len) < 0)
					err_code = NBD_EIO;
				break;
			case NBD_CMD_TRIM:
				if (vmtr_trim(store, offset, len) < 0)
					err_code = NBD_EIO;
				break;
			default:
				err_code = NBD_EINVAL;
				break;
		}

		put_be32(rep, NBD_SIMPLE_REPLY_MAGIC);
		put_be32(rep + 4, err_code);
		memcpy(rep + 8, req + 8, 8);	/* echo handle */
		if (write_exact(conn_fd, rep, sizeof(rep)) < 0)
		{
			rc = -1;
			break;
		}
		if (type == NBD_CMD_READ && err_code == 0 && len > 0)
		{
			if (write_exact(conn_fd, io_buf, len) < 0)
			{
				rc = -1;
				break;
			}
		}
	}

done:
	free(io_buf);
	return rc;
}
