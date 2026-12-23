/*
 * vmtr_agent.c — lightweight, robust in-guest agent baked into initrd.img.
 *
 * Runs as a background daemon (started before switch_root) listening on
 * AF_VSOCK port 10810. Speaks a minimal 4-byte framed protocol:
 *   [0x01, 0x00, port_hi, port_lo] -> TCP connect to 127.0.0.1:port (or ::1),
 *                                     reply 0x00 (OK) or 0x01 (ERR), then relay.
 *   [0x02, 0x00, 0x00,    0x00]    -> graceful shutdown (SIGTERM PID 1, sync, poweroff).
 *   [0x03, 0x00, 0x00,    0x00]    -> ping (reply 0x00).
 *   [0x04, 0x00, len_hi,  len_lo]  -> exec shell command inside guest rootfs:
 *                                     host sends `len` bytes of cmd, agent replies 0x00,
 *                                     streams [0x01, hi, lo] + bytes, then [0x00, code, 0x00].
 *   [0x05, 0x00, plen_hi, plen_lo] -> write file into guest rootfs:
 *                                     host sends `plen` path + 8-byte BE size + bytes; reply 0x00/0x01.
 *   [0x06, 0x00, plen_hi, plen_lo] -> read file from guest rootfs:
 *                                     host sends `plen` path; reply 0x00 + 8-byte BE size + bytes, or 0x01.
 *   [0x07, 0x00, port_hi, port_lo] -> like 0x01, but the relayed bytes are framed (see relay_framed).
 *   [0x08, 0x00, 0x00,    0x00]    -> set the clock: host sends 8 bytes, BE ns since 1970; no reply.
 *
 * The agent starts before the root disk is mounted. 0x04, 0x05 and 0x06 wait for it (see wait_for_root).
 *
 * Shutdown with 0x01 as its second byte only sends SIGTERM to PID 1, which then powers off itself
 * (vm-tr run --init).
 *
 * With vmtr.host_loopback on the kernel command line, TCP connections to 10.0.2.2 are passed to the
 * host's 127.0.0.1, same port: the agent connects to the host's vsock port 10811 and sends the 0x07 header.
 */
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <linux/bpf.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <linux/vm_sockets.h>
#include <unistd.h>

#define VMTR_AGENT_PORT		10810u
#define CMD_TCP_CONNECT		0x01u
#define CMD_SHUTDOWN		0x02u
#define CMD_PING			0x03u
#define CMD_EXEC			0x04u
#define CMD_WRITE_FILE		0x05u
#define CMD_READ_FILE		0x06u
#define CMD_TCP_FRAMED		0x07u
#define CMD_SET_CLOCK		0x08u
#define VMTR_LOOPBACK_PORT	10811u
#define FRAME_MAX			65536

#define MAX_ACTIVE_CONNS	256
#define BUF_SZ				32768

#define ROOT_WAIT_MS		25000	/* below the 30 s that the UIs wait for a command */
#define MOUNTS_WAIT_MS		1000

static atomic_int active_conns = 0;

static int
read_exact(int fd, void *buf, size_t n)
{
	uint8_t    *p = buf;

	while (n > 0)
	{
		ssize_t		r = read(fd, p, n);

		if (r < 0)
		{
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (r == 0)
			return -1;
		p += r;
		n -= (size_t) r;
	}
	return 0;
}

static void
ensure_loopback_up(void)
{
	int			fd = socket(AF_INET, SOCK_DGRAM, 0);
	struct ifreq ifr;

	if (fd < 0)
		return;
	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, "lo", IFNAMSIZ - 1);
	if (ioctl(fd, SIOCGIFFLAGS, &ifr) == 0 && !(ifr.ifr_flags & IFF_UP))
	{
		ifr.ifr_flags |= IFF_UP | IFF_RUNNING;
		(void) ioctl(fd, SIOCSIFFLAGS, &ifr);
	}
	close(fd);
}

static int
connect_localhost(uint16_t port)
{
	int			fd;
	int			one = 1;

	/* Try IPv4 127.0.0.1 first. */
	fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd >= 0)
	{
		struct sockaddr_in sa;

		memset(&sa, 0, sizeof(sa));
		sa.sin_family = AF_INET;
		sa.sin_port = htons(port);
		sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
		if (connect(fd, (struct sockaddr *) &sa, sizeof(sa)) == 0)
		{
			setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
			return fd;
		}
		close(fd);
	}

	/* Fallback to IPv6 ::1. */
	fd = socket(AF_INET6, SOCK_STREAM, 0);
	if (fd >= 0)
	{
		struct sockaddr_in6 sa6;

		memset(&sa6, 0, sizeof(sa6));
		sa6.sin6_family = AF_INET6;
		sa6.sin6_port = htons(port);
		sa6.sin6_addr = in6addr_loopback;
		if (connect(fd, (struct sockaddr *) &sa6, sizeof(sa6)) == 0)
		{
			setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
			return fd;
		}
		close(fd);
	}
	return -1;
}

/* Single-thread bidirectional relay using poll() with clean half-close handling. */
static void
relay_fds(int a, int b)
{
	uint8_t    *ab = malloc(BUF_SZ);
	uint8_t    *ba = malloc(BUF_SZ);
	size_t		ab_len = 0,
				ab_off = 0;
	size_t		ba_len = 0,
				ba_off = 0;
	int			a_eof = 0,
				b_eof = 0;

	if (!ab || !ba)
	{
		free(ab);
		free(ba);
		return;
	}

	fcntl(a, F_SETFL, fcntl(a, F_GETFL, 0) | O_NONBLOCK);
	fcntl(b, F_SETFL, fcntl(b, F_GETFL, 0) | O_NONBLOCK);

	while (!(a_eof && ab_len == 0 && b_eof && ba_len == 0))
	{
		struct pollfd pfd[2];

		pfd[0].fd = a;
		pfd[0].events = 0;
		pfd[0].revents = 0;
		if (!a_eof && ab_len == 0)
			pfd[0].events |= POLLIN;
		if (ba_len > 0)
			pfd[0].events |= POLLOUT;

		pfd[1].fd = b;
		pfd[1].events = 0;
		pfd[1].revents = 0;
		if (!b_eof && ba_len == 0)
			pfd[1].events |= POLLIN;
		if (ab_len > 0)
			pfd[1].events |= POLLOUT;

		int			rc = poll(pfd, 2, 30000);

		if (rc < 0)
		{
			if (errno == EINTR)
				continue;
			break;
		}
		if (rc == 0)
			continue;

		/* Read from a -> ab */
		if (pfd[0].revents & (POLLIN | POLLHUP | POLLERR))
		{
			ssize_t		r = read(a, ab, BUF_SZ);

			if (r > 0)
			{
				ab_len = (size_t) r;
				ab_off = 0;
			}
			else if (r == 0 || (errno != EAGAIN && errno != EWOULDBLOCK))
			{
				a_eof = 1;
				if (ab_len == 0)
					shutdown(b, SHUT_WR);
			}
		}

		/* Read from b -> ba */
		if (pfd[1].revents & (POLLIN | POLLHUP | POLLERR))
		{
			ssize_t		r = read(b, ba, BUF_SZ);

			if (r > 0)
			{
				ba_len = (size_t) r;
				ba_off = 0;
			}
			else if (r == 0 || (errno != EAGAIN && errno != EWOULDBLOCK))
			{
				b_eof = 1;
				if (ba_len == 0)
					shutdown(a, SHUT_WR);
			}
		}

		/* Write ab -> b */
		if (ab_len > 0 && (pfd[1].revents & (POLLOUT | POLLERR | POLLHUP)))
		{
			ssize_t		w = write(b, ab + ab_off, ab_len);

			if (w > 0)
			{
				ab_off += (size_t) w;
				ab_len -= (size_t) w;
				if (ab_len == 0 && a_eof)
					shutdown(b, SHUT_WR);
			}
			else if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK)
			{
				ab_len = 0;
				a_eof = 1;
				b_eof = 1;
			}
		}

		/* Write ba -> a */
		if (ba_len > 0 && (pfd[0].revents & (POLLOUT | POLLERR | POLLHUP)))
		{
			ssize_t		w = write(a, ba + ba_off, ba_len);

			if (w > 0)
			{
				ba_off += (size_t) w;
				ba_len -= (size_t) w;
				if (ba_len == 0 && b_eof)
					shutdown(a, SHUT_WR);
			}
			else if (w < 0 && errno != EAGAIN && errno != EWOULDBLOCK)
			{
				ba_len = 0;
				a_eof = 1;
				b_eof = 1;
			}
		}
	}

	free(ab);
	free(ba);
}

static int
write_exact(int fd, const void *buf, size_t n)
{
	const uint8_t *p = buf;

	while (n > 0)
	{
		ssize_t		w = write(fd, p, n);

		if (w < 0)
		{
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (w == 0)
			return -1;
		p += w;
		n -= (size_t) w;
	}
	return 0;
}

struct relay
{
	int			tcp;
	int			vsock;
};

static void
relay_abort(struct relay *r)
{
	shutdown(r->tcp, SHUT_RDWR);
	shutdown(r->vsock, SHUT_RDWR);
}

static void *
relay_send(void *arg)
{
	struct relay *r = arg;
	uint8_t    *buf = malloc(4 + FRAME_MAX);

	while (buf)
	{
		ssize_t		n = read(r->tcp, buf + 4, FRAME_MAX);

		if (n < 0 && errno == EINTR)
			continue;
		if (n < 0)
			break;
		uint32_t	len = htonl((uint32_t) n);

		memcpy(buf, &len, 4);
		if (write_exact(r->vsock, buf, (size_t) n + 4) < 0)
			break;
		if (n == 0)
		{
			free(buf);
			return NULL;
		}
	}
	free(buf);
	relay_abort(r);
	return NULL;
}

/*
 * Relay until both directions have ended. On vsock every chunk is preceded by its length (4 bytes, BE)
 * and length 0 ends a direction, rather than a vsock half-close: with blocking relays, one right behind
 * data on its way to the host was seen to get lost, which left the other side waiting for the end.
 */
static void
relay_framed(int tcp, int vsock)
{
	struct relay r = {tcp, vsock};
	uint8_t    *buf = malloc(FRAME_MAX);
	pthread_t	tid;
	uint32_t	len;

	if (!buf || pthread_create(&tid, NULL, relay_send, &r) != 0)
	{
		free(buf);
		return;
	}
	for (;;)
	{
		if (read_exact(vsock, &len, 4) < 0 || (len = ntohl(len)) > FRAME_MAX)
		{
			relay_abort(&r);
			break;
		}
		if (len == 0)
		{
			shutdown(tcp, SHUT_WR);
			break;
		}
		if (read_exact(vsock, buf, len) < 0 || write_exact(tcp, buf, len) < 0)
		{
			relay_abort(&r);
			break;
		}
	}
	pthread_join(tid, NULL);
	free(buf);
}

/* A big difference (the Mac slept) is one step; a small one is slewed. */
static void
set_clock(int64_t ns)
{
	struct timespec want = {ns / 1000000000, ns % 1000000000};
	struct timespec have;

	clock_gettime(CLOCK_REALTIME, &have);
	int64_t		diff = ns - (have.tv_sec * 1000000000LL + have.tv_nsec);

	if (diff > 100000000 || diff < -100000000)
		(void) clock_settime(CLOCK_REALTIME, &want);
	else
	{
		struct timeval d = {0, diff / 1000};

		if (d.tv_usec < 0)
		{
			d.tv_sec = -1;
			d.tv_usec += 1000000;
		}
		(void) adjtime(&d, NULL);
	}
}

/* A guest connection to 10.0.2.2: its local port is the port it asked for. */
static void *
handle_loopback(void *arg)
{
	int			tfd = (int) (intptr_t) arg;
	int			vfd = socket(AF_VSOCK, SOCK_STREAM, 0);
	int			one = 1;
	struct sockaddr_vm host = {.svm_family = AF_VSOCK,.svm_cid = VMADDR_CID_HOST,.svm_port = VMTR_LOOPBACK_PORT};
	struct sockaddr_in to;
	socklen_t	len = sizeof(to);
	uint8_t		status = 0x01;

	setsockopt(tfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	if (vfd >= 0 && getsockname(tfd, (struct sockaddr *) &to, &len) == 0 &&
		connect(vfd, (struct sockaddr *) &host, sizeof(host)) == 0)
	{
		uint16_t	port = ntohs(to.sin_port);
		uint8_t		hdr[4] = {CMD_TCP_FRAMED, 0x00, (uint8_t) (port >> 8), (uint8_t) (port & 0xff)};

		if (write_exact(vfd, hdr, 4) < 0 || read_exact(vfd, &status, 1) < 0)
			status = 0x01;
	}
	if (status == 0x00)
		relay_framed(tfd, vfd);
	else
	{
		/* Nothing listens there: reset instead of a clean close. */
		struct linger now = {1, 0};

		setsockopt(tfd, SOL_SOCKET, SO_LINGER, &now, sizeof(now));
	}
	close(tfd);
	if (vfd >= 0)
		close(vfd);
	return NULL;
}

static int
bpf(int cmd, union bpf_attr *attr)
{
	return (int) syscall(SYS_bpf, cmd, attr, sizeof(*attr));
}

#define INSN(c, d, s, o, i) ((struct bpf_insn){.code = c, .dst_reg = d, .src_reg = s, .off = o, .imm = i})
#define LOAD(d, s, o)	INSN(BPF_LDX | BPF_MEM | BPF_W, d, s, o, 0)
#define MOV(d, s)		INSN(BPF_ALU64 | BPF_MOV | BPF_X, d, s, 0, 0)
#define MOVI(d, i)		INSN(BPF_ALU64 | BPF_MOV | BPF_K, d, 0, 0, i)
#define CALL(f)			INSN(BPF_JMP | BPF_CALL, 0, 0, 0, f)

/*
 * One listener for every TCP port of 10.0.2.2, which becomes an address of the guest's own: a BPF program
 * at the kernel's socket lookup hands it each connection to that address. Returns the listener, or -1.
 */
static int
listen_loopback(void)
{
	struct sockaddr_in sa = {.sin_family = AF_INET,.sin_addr.s_addr = inet_addr("10.0.2.2")};
	struct ifreq ifr = {.ifr_name = "lo:1"};
	int			fd = socket(AF_INET, SOCK_STREAM, 0);
	int			zero = 0;

	if (fd < 0)
		return -1;
	memcpy(&ifr.ifr_addr, &sa, sizeof(sa));
	if (ioctl(fd, SIOCSIFADDR, &ifr) < 0)
		return -1;
	((struct sockaddr_in *) &ifr.ifr_netmask)->sin_addr.s_addr = 0xffffffff;
	if (ioctl(fd, SIOCSIFNETMASK, &ifr) < 0 ||
		bind(fd, (struct sockaddr *) &sa, sizeof(sa)) < 0 || listen(fd, 128) < 0)
		return -1;

	union bpf_attr a = {.map_type = BPF_MAP_TYPE_SOCKMAP,.key_size = 4,.value_size = 8,.max_entries = 1};
	int			map = bpf(BPF_MAP_CREATE, &a);
	uint64_t	sock = (uint64_t) fd;

	a = (union bpf_attr) {.map_fd = (uint32_t) map,.key = (uintptr_t) &zero,.value = (uintptr_t) &sock};
	if (map < 0 || bpf(BPF_MAP_UPDATE_ELEM, &a) < 0)
		return -1;

	/* if (ctx->local_ip4 == 10.0.2.2 && ctx->protocol == TCP) bpf_sk_assign(ctx, map[0], 0); return SK_PASS; */
	struct bpf_insn prog[] = {
		MOV(6, 1),
		LOAD(2, 6, offsetof(struct bpf_sk_lookup, local_ip4)),
		INSN(BPF_JMP | BPF_JNE | BPF_K, 2, 0, 16, (int) sa.sin_addr.s_addr),
		LOAD(2, 6, offsetof(struct bpf_sk_lookup, protocol)),
		INSN(BPF_JMP | BPF_JNE | BPF_K, 2, 0, 14, IPPROTO_TCP),
		INSN(BPF_ST | BPF_MEM | BPF_W, 10, 0, -4, 0),
		MOV(2, 10),
		INSN(BPF_ALU64 | BPF_ADD | BPF_K, 2, 0, 0, -4),
		INSN(BPF_LD | BPF_DW | BPF_IMM, 1, BPF_PSEUDO_MAP_FD, 0, map),
		INSN(0, 0, 0, 0, 0),
		CALL(BPF_FUNC_map_lookup_elem),
		INSN(BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 7, 0),
		MOV(7, 0),
		MOV(1, 6),
		MOV(2, 7),
		MOVI(3, 0),
		CALL(BPF_FUNC_sk_assign),
		MOV(1, 7),
		CALL(BPF_FUNC_sk_release),
		MOVI(0, SK_PASS),
		INSN(BPF_JMP | BPF_EXIT, 0, 0, 0, 0),
	};

	a = (union bpf_attr) {
		.prog_type = BPF_PROG_TYPE_SK_LOOKUP,.expected_attach_type = BPF_SK_LOOKUP,
		.insns = (uintptr_t) prog,.insn_cnt = sizeof(prog) / sizeof(*prog),.license = (uintptr_t) "MIT"
	};
	int			code = bpf(BPF_PROG_LOAD, &a);

	if (code < 0)
		return -1;
	/* The link lives as long as this process keeps it open. */
	a = (union bpf_attr) {
		.link_create = {
			.prog_fd = (uint32_t) code,
			.target_fd = (uint32_t) open("/proc/self/ns/net", O_RDONLY),
			.attach_type = BPF_SK_LOOKUP
		}
	};
	return bpf(BPF_LINK_CREATE, &a) < 0 ? -1 : fd;
}

static void *
serve_loopback(void *arg)
{
	int			lfd = (int) (intptr_t) arg;

	for (;;)
	{
		int			cfd = accept(lfd, NULL, NULL);
		pthread_t	tid;

		if (cfd < 0)
			usleep(10000);
		else if (pthread_create(&tid, NULL, handle_loopback, (void *) (intptr_t) cfd) == 0)
			pthread_detach(tid);
		else
			close(cfd);
	}
	return NULL;
}

/* True if the kernel command line has `word`, or, if that ends with '=', a word that starts with it. */
static int
cmdline_has(const char *word)
{
	size_t		len = strlen(word);
	int			prefix = len > 0 && word[len - 1] == '=';

	char		buf[4096];
	int			fd = open("/proc/cmdline", O_RDONLY);
	ssize_t		n = fd < 0 ? -1 : read(fd, buf, sizeof(buf) - 1);

	if (fd >= 0)
		close(fd);
	if (n <= 0)
		return 0;
	buf[n] = '\0';
	for (char *w = strtok(buf, " \n"); w; w = strtok(NULL, " \n"))
		if (prefix ? strncmp(w, word, len) == 0 : strcmp(w, word) == 0)
			return 1;
	return 0;
}

static struct stat initrd_root;
static atomic_int root_ready = 0;

/*
 * Waits until PID 1 has left the initrd for the root disk: before that, commands would run in the initrd
 * and files written there would be lost. Then gives the guest's init a moment to mount /proc and /dev;
 * one that never does is no error. Returns -1 if the disk did not get mounted in time.
 */
static int
wait_for_root(void)
{
	struct stat sb;
	int			ms = 0;

	if (atomic_load(&root_ready))
		return 0;
	while (stat("/proc/1/root", &sb) < 0 ||
		   (sb.st_dev == initrd_root.st_dev && sb.st_ino == initrd_root.st_ino))
	{
		if (ms >= ROOT_WAIT_MS)
			return -1;
		usleep(5000);
		ms += 5;
	}
	for (ms = 0; ms < MOUNTS_WAIT_MS; ms += 5)
	{
		if (access("/proc/1/root/proc/1", F_OK) == 0 && access("/proc/1/root/dev/null", F_OK) == 0)
			break;
		usleep(5000);
	}
	atomic_store(&root_ready, 1);
	return 0;
}

static void
handle_exec(int vfd, uint16_t cmd_len)
{
	char	   *cmd;
	uint8_t		status;
	int			pfd[2];
	pid_t		pid;

	if (cmd_len == 0)
	{
		status = 0x01;
		(void) write(vfd, &status, 1);
		return;
	}
	cmd = malloc((size_t) cmd_len + 1);
	if (!cmd)
	{
		status = 0x01;
		(void) write(vfd, &status, 1);
		return;
	}
	if (read_exact(vfd, cmd, cmd_len) < 0)
	{
		free(cmd);
		return;
	}
	cmd[cmd_len] = '\0';

	if (pipe(pfd) < 0)
	{
		free(cmd);
		status = 0x01;
		(void) write(vfd, &status, 1);
		return;
	}

	pid = fork();
	if (pid < 0)
	{
		close(pfd[0]);
		close(pfd[1]);
		free(cmd);
		status = 0x01;
		(void) write(vfd, &status, 1);
		return;
	}

	if (pid == 0)
	{
		int			devnull = open("/dev/null", O_RDONLY);

		close(vfd);
		close(pfd[0]);
		if (devnull >= 0)
		{
			dup2(devnull, STDIN_FILENO);
			if (devnull > 2)
				close(devnull);
		}
		dup2(pfd[1], STDOUT_FILENO);
		dup2(pfd[1], STDERR_FILENO);
		if (pfd[1] > 2)
			close(pfd[1]);

		/* Enter the switched guest rootfs (PID 1's root). */
		if (chroot("/proc/1/root") == 0)
			(void) chdir("/");

		setenv("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", 1);
		setenv("HOME", "/root", 1);
		execl("/bin/sh", "sh", "-c", cmd, (char *) NULL);
		_exit(127);
	}

	close(pfd[1]);
	free(cmd);

	status = 0x00;
	if (write_exact(vfd, &status, 1) == 0)
	{
		uint8_t		buf[16384];
		ssize_t		r;

		while ((r = read(pfd[0], buf, sizeof(buf))) > 0)
		{
			uint8_t		fhdr[3] = {
				0x01,
				(uint8_t) ((r >> 8) & 0xff),
				(uint8_t) (r & 0xff)
			};

			if (write_exact(vfd, fhdr, 3) < 0 || write_exact(vfd, buf, (size_t) r) < 0)
				break;
		}
	}
	close(pfd[0]);

	int			st = 0;
	uint8_t		exit_code = 1;

	while (waitpid(pid, &st, 0) < 0 && errno == EINTR)
		;
	if (WIFEXITED(st))
		exit_code = (uint8_t) WEXITSTATUS(st);
	else if (WIFSIGNALED(st))
		exit_code = (uint8_t) (128 + WTERMSIG(st));

	uint8_t		end_frame[3] = {0x00, exit_code, 0x00};

	(void) write_exact(vfd, end_frame, 3);
}

static uint64_t
get_be64(const uint8_t *p)
{
	uint64_t	v = 0;

	for (int i = 0; i < 8; i++)
		v = (v << 8) | p[i];
	return v;
}

static void
put_be64(uint8_t *p, uint64_t v)
{
	for (int i = 7; i >= 0; i--)
	{
		p[i] = (uint8_t) (v & 0xff);
		v >>= 8;
	}
}

/* Returns 1 if any user process besides PID 1, vsock-nbd, and vmtr-agent is alive. */
static int
has_other_user_procs(void)
{
	DIR		   *d = opendir("/proc");
	struct dirent *de;
	pid_t		self = getpid();
	int			found = 0;

	if (!d)
		return 0;
	while ((de = readdir(d)) != NULL)
	{
		if (de->d_name[0] < '1' || de->d_name[0] > '9')
			continue;
		pid_t		pid = (pid_t) atoi(de->d_name);

		if (pid <= 1 || pid == self)
			continue;
		char		path[64];
		char		buf[128];

		snprintf(path, sizeof(path), "/proc/%d/cmdline", (int) pid);
		int			fd = open(path, O_RDONLY);

		if (fd < 0)
			continue;
		ssize_t		n = read(fd, buf, sizeof(buf) - 1);

		close(fd);
		if (n <= 0)
			continue; /* kernel thread */
		buf[n] = '\0';
		if (strstr(buf, "vsock-nbd") || strstr(buf, "vmtr-agent") ||
			strcmp(buf, "/bin/sh") == 0 || strcmp(buf, "sh") == 0)
			continue;
		found = 1;
		break;
	}
	closedir(d);
	return found;
}

static void
mkdir_parents(const char *path)
{
	char		tmp[PATH_MAX];
	size_t		len = strlen(path);

	if (len == 0 || len >= sizeof(tmp))
		return;
	memcpy(tmp, path, len + 1);
	for (char *p = tmp + 1; *p; p++)
	{
		if (*p == '/')
		{
			*p = '\0';
			(void) mkdir(tmp, 0755);
			*p = '/';
		}
	}
}

static void
handle_write_file(int vfd, uint16_t path_len)
{
	uint8_t		status = 0x01;
	uint8_t		szbuf[8];
	char	   *path;

	if (path_len == 0 || path_len >= PATH_MAX)
	{
		(void) write_exact(vfd, &status, 1);
		return;
	}
	path = malloc((size_t) path_len + 1);
	if (!path)
	{
		(void) write_exact(vfd, &status, 1);
		return;
	}
	if (read_exact(vfd, path, path_len) < 0 || read_exact(vfd, szbuf, 8) < 0)
	{
		free(path);
		return;
	}
	path[path_len] = '\0';
	uint64_t	file_size = get_be64(szbuf);

	int			pfd[2];

	if (pipe(pfd) < 0)
	{
		free(path);
		(void) write_exact(vfd, &status, 1);
		return;
	}
	pid_t		pid = fork();

	if (pid < 0)
	{
		close(pfd[0]);
		close(pfd[1]);
		free(path);
		(void) write_exact(vfd, &status, 1);
		return;
	}
	if (pid == 0)
	{
		close(vfd);
		close(pfd[1]);
		if (chroot("/proc/1/root") == 0)
			(void) chdir("/");
		mkdir_parents(path);
		int			ofd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);

		if (ofd < 0)
			_exit(1);
		uint8_t		buf[32768];
		ssize_t		r;

		while ((r = read(pfd[0], buf, sizeof(buf))) > 0)
		{
			if (write_exact(ofd, buf, (size_t) r) < 0)
			{
				close(ofd);
				_exit(1);
			}
		}
		fsync(ofd);
		close(ofd);
		close(pfd[0]);
		_exit(0);
	}
	close(pfd[0]);
	free(path);

	uint8_t		buf[32768];
	uint64_t	rem = file_size;
	int			io_ok = 1;

	while (rem > 0)
	{
		size_t		chunk = rem > sizeof(buf) ? sizeof(buf) : (size_t) rem;

		if (read_exact(vfd, buf, chunk) < 0 || write_exact(pfd[1], buf, chunk) < 0)
		{
			io_ok = 0;
			break;
		}
		rem -= chunk;
	}
	close(pfd[1]);

	int			st = 0;

	while (waitpid(pid, &st, 0) < 0 && errno == EINTR)
		;
	if (io_ok && WIFEXITED(st) && WEXITSTATUS(st) == 0)
		status = 0x00;
	(void) write_exact(vfd, &status, 1);
}

static void
handle_read_file(int vfd, uint16_t path_len)
{
	uint8_t		status = 0x01;
	char	   *path;

	if (path_len == 0 || path_len >= PATH_MAX)
	{
		(void) write_exact(vfd, &status, 1);
		return;
	}
	path = malloc((size_t) path_len + 1);
	if (!path)
	{
		(void) write_exact(vfd, &status, 1);
		return;
	}
	if (read_exact(vfd, path, path_len) < 0)
	{
		free(path);
		return;
	}
	path[path_len] = '\0';

	int			pfd[2];

	if (pipe(pfd) < 0)
	{
		free(path);
		(void) write_exact(vfd, &status, 1);
		return;
	}
	pid_t		pid = fork();

	if (pid < 0)
	{
		close(pfd[0]);
		close(pfd[1]);
		free(path);
		(void) write_exact(vfd, &status, 1);
		return;
	}
	if (pid == 0)
	{
		close(vfd);
		close(pfd[0]);
		if (chroot("/proc/1/root") == 0)
			(void) chdir("/");
		int			ifd = open(path, O_RDONLY);
		struct stat sb;

		if (ifd < 0 || fstat(ifd, &sb) < 0 || !S_ISREG(sb.st_mode))
		{
			uint8_t		err = 0x01;

			(void) write_exact(pfd[1], &err, 1);
			if (ifd >= 0)
				close(ifd);
			_exit(1);
		}
		uint8_t		hdr[9];

		hdr[0] = 0x00;
		put_be64(hdr + 1, (uint64_t) sb.st_size);
		if (write_exact(pfd[1], hdr, 9) == 0)
		{
			uint8_t		buf[32768];
			ssize_t		r;

			while ((r = read(ifd, buf, sizeof(buf))) > 0)
			{
				if (write_exact(pfd[1], buf, (size_t) r) < 0)
					break;
			}
		}
		close(ifd);
		close(pfd[1]);
		_exit(0);
	}
	close(pfd[1]);
	free(path);

	uint8_t		buf[32768];
	ssize_t		r;

	while ((r = read(pfd[0], buf, sizeof(buf))) > 0)
	{
		if (write_exact(vfd, buf, (size_t) r) < 0)
			break;
	}
	close(pfd[0]);
	int			st = 0;

	while (waitpid(pid, &st, 0) < 0 && errno == EINTR)
		;
}

static void *
handle_client(void *arg)
{
	int			vfd = (int) (intptr_t) arg;
	uint8_t		hdr[4];
	uint8_t		status;

	if (read_exact(vfd, hdr, sizeof(hdr)) < 0)
		goto out;

	if (hdr[0] == CMD_PING)
	{
		status = 0x00;
		(void) write(vfd, &status, 1);
	}
	else if (hdr[0] == CMD_SHUTDOWN)
	{
		status = 0x00;
		(void) write(vfd, &status, 1);
		close(vfd);
		atomic_fetch_sub(&active_conns, 1);
		/* Ask PID 1 to stop cleanly, wait only while other user processes drain (up to 2s), then sync & poweroff. */
		(void) kill(1, SIGTERM);
		if (hdr[1] == 0x01)
			return NULL;
		for (int i = 0; i < 40; i++)
		{
			usleep(50000);
			if (!has_other_user_procs())
				break;
		}
		sync();
		(void) reboot(RB_POWER_OFF);
		return NULL;
	}
	else if (hdr[0] == CMD_TCP_CONNECT || hdr[0] == CMD_TCP_FRAMED)
	{
		uint16_t	port = (uint16_t) (((uint16_t) hdr[2] << 8) | hdr[3]);
		int			tfd = connect_localhost(port);

		if (tfd < 0)
		{
			ensure_loopback_up();
			tfd = connect_localhost(port);
		}
		if (tfd < 0)
		{
			status = 0x01;
			(void) write(vfd, &status, 1);
			goto out;
		}
		status = 0x00;
		if (write(vfd, &status, 1) == 1)
		{
			if (hdr[0] == CMD_TCP_FRAMED)
				relay_framed(tfd, vfd);
			else
				relay_fds(vfd, tfd);
		}
		close(tfd);
	}
	else if (hdr[0] == CMD_SET_CLOCK)
	{
		uint8_t		ns[8];

		if (read_exact(vfd, ns, sizeof(ns)) == 0)
			set_clock((int64_t) get_be64(ns));
	}
	else if ((hdr[0] == CMD_EXEC || hdr[0] == CMD_WRITE_FILE || hdr[0] == CMD_READ_FILE) &&
			 wait_for_root() < 0)
	{
		status = 0x01;
		(void) write(vfd, &status, 1);
	}
	else if (hdr[0] == CMD_EXEC)
	{
		uint16_t	cmd_len = (uint16_t) (((uint16_t) hdr[2] << 8) | hdr[3]);

		handle_exec(vfd, cmd_len);
	}
	else if (hdr[0] == CMD_WRITE_FILE)
	{
		uint16_t	plen = (uint16_t) (((uint16_t) hdr[2] << 8) | hdr[3]);

		handle_write_file(vfd, plen);
	}
	else if (hdr[0] == CMD_READ_FILE)
	{
		uint16_t	plen = (uint16_t) (((uint16_t) hdr[2] << 8) | hdr[3]);

		handle_read_file(vfd, plen);
	}
	else
	{
		status = 0x01;
		(void) write(vfd, &status, 1);
	}

out:
	close(vfd);
	atomic_fetch_sub(&active_conns, 1);
	return NULL;
}

int
main(void)
{
	int			lfd;
	struct sockaddr_vm sa;

	signal(SIGPIPE, SIG_IGN);
	ensure_loopback_up();

	/* With these /init stays in the initrd, and commands run there. */
	if (cmdline_has("vmtr.init=") || cmdline_has("vmtr.build=") || stat("/", &initrd_root) < 0)
		atomic_store(&root_ready, 1);

	lfd = socket(AF_VSOCK, SOCK_STREAM, 0);
	if (lfd < 0)
		return 1;
	memset(&sa, 0, sizeof(sa));
	sa.svm_family = AF_VSOCK;
	sa.svm_cid = VMADDR_CID_ANY;
	sa.svm_port = VMTR_AGENT_PORT;
	if (bind(lfd, (struct sockaddr *) &sa, sizeof(sa)) < 0 || listen(lfd, 128) < 0)
	{
		close(lfd);
		return 1;
	}

	int			loopback_fd = -1;

	if (cmdline_has("vmtr.host_loopback") && (loopback_fd = listen_loopback()) < 0)
		fprintf(stderr, "[vmtr-agent] no host loopback on 10.0.2.2: %s\n", strerror(errno));

	/* Daemonize so /init can proceed directly to switch_root. */
	pid_t		pid = fork();

	if (pid < 0)
		return 1;
	if (pid > 0)
		return 0;
	setsid();

	if (loopback_fd >= 0)
	{
		pthread_t	tid;

		if (pthread_create(&tid, NULL, serve_loopback, (void *) (intptr_t) loopback_fd) == 0)
			pthread_detach(tid);
	}

	for (;;)
	{
		int			cfd = accept(lfd, NULL, NULL);

		if (cfd < 0)
		{
			if (errno == EINTR)
				continue;
			usleep(10000);
			continue;
		}
		if (atomic_fetch_add(&active_conns, 1) >= MAX_ACTIVE_CONNS)
		{
			atomic_fetch_sub(&active_conns, 1);
			close(cfd);
			continue;
		}
		pthread_t	tid;

		if (pthread_create(&tid, NULL, handle_client, (void *) (intptr_t) cfd) == 0)
			pthread_detach(tid);
		else
		{
			atomic_fetch_sub(&active_conns, 1);
			close(cfd);
		}
	}
}
