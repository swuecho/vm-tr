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
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <linux/vm_sockets.h>
#include <unistd.h>

#define VMTR_AGENT_PORT		10810u
#define CMD_TCP_CONNECT		0x01u
#define CMD_SHUTDOWN		0x02u
#define CMD_PING			0x03u
#define CMD_EXEC			0x04u

#define MAX_ACTIVE_CONNS	256
#define BUF_SZ				32768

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
		/* Ask PID 1 to stop cleanly, then sync & power off if still alive. */
		(void) kill(1, SIGTERM);
		sleep(2);
		sync();
		(void) reboot(RB_POWER_OFF);
		return NULL;
	}
	else if (hdr[0] == CMD_TCP_CONNECT)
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
			relay_fds(vfd, tfd);
		close(tfd);
	}
	else if (hdr[0] == CMD_EXEC)
	{
		uint16_t	cmd_len = (uint16_t) (((uint16_t) hdr[2] << 8) | hdr[3]);

		handle_exec(vfd, cmd_len);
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

	/* Daemonize so /init can proceed directly to switch_root. */
	pid_t		pid = fork();

	if (pid < 0)
		return 1;
	if (pid > 0)
		return 0;
	setsid();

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
