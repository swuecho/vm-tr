#!/bin/sh
# scripts/make-guest.sh — builds a minimal ARM64 Alpine Linux kernel (vmlinuz),
# direct vsock-to-NBD initramfs (initrd.img), and 256 MB ext4 rootfs (rootfs.raw)
# using Docker (linux/arm64).
#
# Output: guest/vmlinuz, guest/initrd.img, guest/rootfs.raw
set -e
cd "$(dirname "$0")/.."
OUT="$PWD/guest"
mkdir -p "$OUT"

docker run --rm --platform linux/arm64 -v "$OUT:/out" -v "$PWD/scripts:/scripts:ro" alpine:3.21 sh -eux -c '
apk add --no-cache linux-virt linux-headers gcc musl-dev busybox-static e2fsprogs cpio gzip kmod

# 1. Extract uncompressed ARM64 Image from Alpine EFI zboot vmlinuz-virt
apk add --no-cache python3
python3 - << 'PYEOF'
import struct, gzip
with open("/boot/vmlinuz-virt", "rb") as f:
    data = f.read()
if data[4:8] == b"zimg":
    off, sz = struct.unpack_from("<II", data, 8)
    raw = gzip.decompress(data[off:off+sz])
    with open("/out/vmlinuz", "wb") as out:
        out.write(raw)
elif data[:2] == b"\x1f\x8b":
    with open("/out/vmlinuz", "wb") as out:
        out.write(gzip.decompress(data))
else:
    with open("/out/vmlinuz", "wb") as out:
        out.write(data)
PYEOF

# 2. Build static vsock-nbd attach binary (zero socat hop: kernel NBD talks directly over AF_VSOCK!)
cat > /tmp/vsock_nbd.c << '\''EOF'\''
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/ioctl.h>
#include <linux/nbd.h>
#include <linux/vm_sockets.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef struct Relay { int from; int to; } Relay;
static void *relay_loop(void *arg) {
    Relay *r = arg;
    uint8_t *buf = malloc(65536);
    ssize_t n;
    while ((n = read(r->from, buf, 65536)) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(r->to, buf + off, (size_t)(n - off));
            if (w <= 0) { free(buf); shutdown(r->to, SHUT_WR); return NULL; }
            off += w;
        }
    }
    free(buf);
    shutdown(r->to, SHUT_WR);
    return NULL;
}

static uint32_t get_be32(const uint8_t *p) {
    return ((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];
}
static uint64_t get_be64(const uint8_t *p) {
    return ((uint64_t)get_be32(p)<<32)|get_be32(p+4);
}
static void put_be16(uint8_t *p, uint16_t v) { p[0]=v>>8; p[1]=v; }
static void put_be32(uint8_t *p, uint32_t v) { p[0]=v>>24; p[1]=v>>16; p[2]=v>>8; p[3]=v; }
static void put_be64(uint8_t *p, uint64_t v) { put_be32(p, v>>32); put_be32(p+4, v); }

static void rfull(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n > 0) {
        ssize_t r = read(fd, p, n);
        if (r <= 0) { perror("read"); exit(1); }
        p += r; n -= (size_t)r;
    }
}
static void wfull(int fd, const void *buf, size_t n) {
    const uint8_t *p = buf;
    while (n > 0) {
        ssize_t w = write(fd, p, n);
        if (w <= 0) { perror("write"); exit(1); }
        p += w; n -= (size_t)w;
    }
}

int main(int argc, char **argv) {
    const char *dev = argc > 1 ? argv[1] : "/dev/nbd0";
    unsigned int port = argc > 2 ? (unsigned int)atoi(argv[2]) : 10809;

    int sfd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (sfd < 0) { perror("socket(AF_VSOCK)"); return 1; }
    struct sockaddr_vm sa;
    memset(&sa, 0, sizeof(sa));
    sa.svm_family = AF_VSOCK;
    sa.svm_cid = VMADDR_CID_HOST; /* 2 */
    sa.svm_port = port;
    if (connect(sfd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        perror("connect(vsock)"); return 1;
    }

    /* NBD fixed-newstyle handshake -> NBD_OPT_GO */
    uint8_t hello[18];
    rfull(sfd, hello, sizeof(hello));
    if (get_be64(hello) != 0x4e42444d41474943ULL) {
        fprintf(stderr, "bad NBD magic\n"); return 1;
    }
    uint8_t cflags[4];
    put_be32(cflags, 3u);
    wfull(sfd, cflags, 4);

    uint8_t opt[22];
    put_be64(opt, 0x49484156454f5054ULL);
    put_be32(opt + 8, 7u);  /* NBD_OPT_GO */
    put_be32(opt + 12, 6u); /* payload len */
    put_be32(opt + 16, 0u); /* export name len = 0 */
    put_be16(opt + 20, 0u); /* info req count = 0 */
    wfull(sfd, opt, sizeof(opt));

    uint64_t export_size = 0;
    for (;;) {
        uint8_t rhdr[20];
        rfull(sfd, rhdr, sizeof(rhdr));
        uint32_t rtype = get_be32(rhdr + 12);
        uint32_t rlen = get_be32(rhdr + 16);
        uint8_t payload[64];
        if (rlen > sizeof(payload)) { fprintf(stderr, "reply too big\n"); return 1; }
        if (rlen > 0) rfull(sfd, payload, rlen);
        if (rtype == 3u && rlen >= 10 && ((payload[0]<<8)|payload[1]) == 0) {
            export_size = get_be64(payload + 2);
        } else if (rtype == 1u) {
            break;
        }
    }
    if (export_size == 0) { fprintf(stderr, "zero export size\n"); return 1; }

    int sp[2];
    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sp) < 0) { perror("socketpair"); return 1; }

    int nfd = open(dev, O_RDWR);
    if (nfd < 0) { perror(dev); return 1; }
    if (ioctl(nfd, NBD_SET_BLKSIZE, 4096UL) < 0 ||
        ioctl(nfd, NBD_SET_SIZE_BLOCKS, export_size / 4096UL) < 0 ||
        ioctl(nfd, NBD_CLEAR_SOCK) < 0 ||
        /* Without these the kernel takes a write as durable and never sends a flush. */
        ioctl(nfd, NBD_SET_FLAGS, (unsigned long)(NBD_FLAG_HAS_FLAGS | NBD_FLAG_SEND_FLUSH)) < 0 ||
        ioctl(nfd, NBD_SET_SOCK, sp[0]) < 0) {
        perror("nbd ioctl"); return 1;
    }

    pid_t pid = fork();
    if (pid < 0) { perror("fork"); return 1; }
    if (pid == 0) {
        setsid();
        pthread_t t1, t2;
        Relay r1 = { .from = sp[1], .to = sfd };
        Relay r2 = { .from = sfd, .to = sp[1] };
        pthread_create(&t1, NULL, relay_loop, &r1);
        pthread_create(&t2, NULL, relay_loop, &r2);
        ioctl(nfd, NBD_DO_IT);
        ioctl(nfd, NBD_CLEAR_QUE);
        ioctl(nfd, NBD_CLEAR_SOCK);
        _exit(0);
    }
    close(sp[0]); close(sp[1]); close(sfd); close(nfd);
    printf("[vsock-nbd] attached %s (%llu MB) over vsock:%u\n",
           dev, (unsigned long long)(export_size >> 20), port);
    return 0;
}
EOF
gcc -O2 -static /tmp/vsock_nbd.c -lpthread -o /tmp/vsock-nbd
gcc -O2 -Wall -Wextra -static /scripts/vmtr_agent.c -lpthread -o /tmp/vmtr-agent

# 3. Assemble initramfs
KVER=$(ls /lib/modules | head -1)
IR=/tmp/initrd
mkdir -p "$IR/bin" "$IR/sbin" "$IR/proc" "$IR/sys" "$IR/dev" "$IR/newroot" "$IR/lib/modules/$KVER"
cp /bin/busybox.static "$IR/bin/busybox"
cp /tmp/vsock-nbd "$IR/sbin/vsock-nbd"
cp /tmp/vmtr-agent "$IR/sbin/vmtr-agent"
for cmd in sh mount umount mkdir sleep switch_root modprobe insmod ls cat dmesg poweroff echo tar gzip gunzip find rm cp mv sed awk grep ln chmod touch sync ip udhcpc chroot hostname; do
  ln -s busybox "$IR/bin/$cmd"
done

# Copy mke2fs and its shared libs so initrd can format ext4 directly for `vm-tr pull`
cp /sbin/mke2fs "$IR/sbin/mke2fs"
for lib in $(ldd /sbin/mke2fs | awk '\''/=>/ {print $3} /ld-musl/ {print $1}'\''); do
  if [ -e "$lib" ]; then
    mkdir -p "$IR$(dirname "$lib")"
    cp -L "$lib" "$IR$lib"
  fi
done

# Copy kernel modules needed for vsock + nbd + ext4 + virtiofs + virtio_net
cp /lib/modules/$KVER/modules.* "$IR/lib/modules/$KVER/" 2>/dev/null || true
for sub in kernel/drivers/block/nbd* kernel/drivers/block/virtio_blk* kernel/drivers/char/hw_random/rng-core* kernel/drivers/char/hw_random/virtio-rng* kernel/net/vmw_vsock kernel/net/packet kernel/drivers/virtio kernel/drivers/char/virtio_console* kernel/drivers/net/virtio_net* kernel/drivers/net/net_failover* kernel/net/core/failover* kernel/fs/ext4 kernel/fs/overlayfs kernel/fs/jbd2 kernel/fs/mbcache* kernel/fs/fuse kernel/lib/crc* kernel/crypto/crc*; do
  for p in /lib/modules/$KVER/$sub; do
    if [ -e "$p" ]; then
      rel=${p#/lib/modules/$KVER/}
      mkdir -p "$IR/lib/modules/$KVER/$(dirname "$rel")"
      cp -a "$p" "$IR/lib/modules/$KVER/$rel"
    fi
  done
done
depmod -b "$IR" "$KVER"

cat > "$IR/init" << '\''EOF'\''
#!/bin/sh
export PATH=/bin:/sbin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev

# First: without entropy from the host the kernel can take ~10 s to have any, and programs wait for it.
modprobe virtio-rng 2>/dev/null || true
modprobe virtio_console 2>/dev/null || true
modprobe virtio_blk 2>/dev/null || true
modprobe overlay 2>/dev/null || true
modprobe vmw_vsock_virtio_transport 2>/dev/null || true
modprobe nbd max_part=8
modprobe crc32c_generic 2>/dev/null || true
modprobe ext4 2>/dev/null || true
modprobe virtiofs 2>/dev/null || true
modprobe virtio_net 2>/dev/null || true
modprobe af_packet 2>/dev/null || true

# vmtr.root=DEV: the root disk (default: the .vmtr file, over NBD); vmtr.build=SCRIPT: one-shot OCI builder;
# vmtr.init=SCRIPT: runs as PID 1 here, with no root mounted (vm-tr run --init).
ROOT_DEV=/dev/nbd0
BUILD_SCRIPT=""
INIT_SCRIPT=""
for arg in $(cat /proc/cmdline); do
  case "$arg" in
    vmtr.root=*) ROOT_DEV="${arg#vmtr.root=}" ;;
    vmtr.build=*) BUILD_SCRIPT="${arg#vmtr.build=}" ;;
    vmtr.init=*) INIT_SCRIPT="${arg#vmtr.init=}" ;;
  esac
done

# mount_shares ROOT: the --mount folders, under ROOT.
mount_shares() {
  for arg in $(cat /proc/cmdline); do
    case "$arg" in
      vmtr.mount=*)
        spec="${arg#vmtr.mount=}"
        tag="${spec%%:*}"
        gpath="${spec#*:}"
        mkdir -p "$1$gpath"
        mount -t virtiofs "$tag" "$1$gpath" || echo "[init] virtiofs mount failed: $tag -> $gpath"
        ;;
    esac
  done
}

/sbin/vmtr-agent
if [ "$ROOT_DEV" = /dev/nbd0 ]; then
  /sbin/vsock-nbd /dev/nbd0 10809
  while [ "$(cat /sys/block/nbd0/size 2>/dev/null)" = "0" ]; do sleep 0.05; done
fi

if [ -n "$INIT_SCRIPT" ]; then
  mount_shares ""
  [ -r "$INIT_SCRIPT" ] && exec sh "$INIT_SCRIPT"
  echo "[init] cannot read $INIT_SCRIPT"
  poweroff -f
fi

if [ -n "$BUILD_SCRIPT" ]; then
  mount_shares ""
  sh "$BUILD_SCRIPT"
  RC=$?
  sync
  echo "[vmtr-build] exit=$RC"
  poweroff -f
fi

mount -t ext4 "$ROOT_DEV" /newroot || mount -t ext4 -o ro "$ROOT_DEV" /newroot
mount_shares /newroot
exec switch_root /newroot /sbin/init
EOF
chmod +x "$IR/init"
(cd "$IR" && find . | cpio -H newc -o --quiet | gzip -9 > /out/initrd.img)

# 4. Build minimal 256 MB Alpine ext4 rootfs
RF=/tmp/rootfs
mkdir -p "$RF/bin" "$RF/sbin" "$RF/etc" "$RF/proc" "$RF/sys" "$RF/dev" "$RF/tmp" "$RF/root" "$RF/var" "$RF/run" "$RF/usr/bin"
cp /bin/busybox.static "$RF/bin/busybox"
for cmd in $(/bin/busybox.static --list); do
  case "$cmd" in busybox|init) continue ;; esac
  ln -s busybox "$RF/bin/$cmd"
done
echo "vm-tr" > "$RF/etc/hostname"
echo "root:x:0:0:root:/root:/bin/sh" > "$RF/etc/passwd"
echo "root:x:0:" > "$RF/etc/group"

cat > "$RF/sbin/udhcpc.script" << '\''EOF'\''
#!/bin/sh
case "$1" in
  deconfig)
    ip addr flush dev "$interface" 2>/dev/null || true
    ;;
  bound|renew)
    ip addr flush dev "$interface" 2>/dev/null || true
    ip addr add "$ip/${mask:-24}" dev "$interface"
    if [ -n "$router" ]; then
      for r in $router; do
        ip route replace default via "$r" dev "$interface"
        break
      done
    fi
    if [ -n "$dns" ]; then
      : > /etc/resolv.conf
      for d in $dns; do
        echo "nameserver $d" >> /etc/resolv.conf
      done
    fi
    ;;
esac
EOF
chmod +x "$RF/sbin/udhcpc.script"

cat > "$RF/sbin/init" << '\''EOF'\''
#!/bin/sh
export PATH=/bin:/sbin:/usr/bin:/usr/sbin
export HOME=/root
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
hostname -F /etc/hostname
ip link set lo up 2>/dev/null || true
if [ -d /sys/class/net/eth0 ]; then
  ip link set eth0 up 2>/dev/null || true
  udhcpc -i eth0 -q -n -s /sbin/udhcpc.script >/dev/null 2>&1 &
fi
echo ""
echo "=== Welcome to Alpine Linux on vm-tr (single-file CoW .vmtr over vsock/NBD) ==="
uname -a
df -h /
echo ""
echo "BusyBox tools only, no package manager. For apk, pip or npm: vm-tr pull alpine:3.21"
echo ""
while true; do
  # A session of its own that opens the console: without a controlling terminal there is
  # no job control, and Ctrl-C stops nothing.
  if [ -c /dev/hvc0 ]; then
    setsid sh -c '\''exec sh </dev/hvc0 >/dev/hvc0 2>&1'\''
  else
    /bin/sh
  fi
  echo "Shell exited; powering off..."
  sync
  poweroff -f
done
EOF
chmod +x "$RF/sbin/init"

mke2fs -q -d "$RF" -t ext4 -b 4096 -L vmtr-root /out/rootfs.raw 256M
ls -lh /out/vmlinuz /out/initrd.img /out/rootfs.raw
'
