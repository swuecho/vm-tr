#!/bin/sh
# examples/postgres/build-pg-image.sh
# Builds an ARM64 Alpine Linux + PostgreSQL base image (guest/pg-base.vmtr)
# pre-seeded with sample data and a vsock-to-localhost TCP forwarder on port 5432.
set -e
cd "$(dirname "$0")/../.."
ROOT="$PWD"
OUT="$ROOT/guest"
BIN="$ROOT/.build/release/vm-tr"

[ -x "$BIN" ] || make build
[ -f "$OUT/vmlinuz" ] && [ -f "$OUT/initrd.img" ] || "$ROOT/scripts/make-guest.sh"

docker run --rm --platform linux/arm64 -v "$OUT:/out" alpine:3.21 sh -eux -c '
apk add --no-cache postgresql17 postgresql17-client gcc musl-dev linux-headers e2fsprogs

# Build tiny generic vsock-to-localhost TCP forwarder (listens on AF_VSOCK:PORT -> 127.0.0.1:PORT)
cat > /tmp/vsock_tcp.c << '\''EOF'\''
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <linux/vm_sockets.h>
#include <unistd.h>

typedef struct Pair { int src; int dst; } Pair;
static void *pump(void *arg) {
    Pair *p = arg;
    uint8_t *buf = malloc(65536);
    ssize_t n;
    while ((n = read(p->src, buf, 65536)) > 0) {
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(p->dst, buf + off, (size_t)(n - off));
            if (w <= 0) { free(buf); shutdown(p->dst, SHUT_WR); return NULL; }
            off += w;
        }
    }
    free(buf);
    shutdown(p->dst, SHUT_WR);
    return NULL;
}

typedef struct ConnArg { int vfd; uint16_t port; } ConnArg;
static void *handle_conn(void *arg) {
    ConnArg *ca = arg;
    int vfd = ca->vfd;
    uint16_t port = ca->port;
    free(ca);

    int tfd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in sa;
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons(port);
    sa.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (tfd < 0 || connect(tfd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
        if (tfd >= 0) close(tfd);
        close(vfd);
        return NULL;
    }
    pthread_t t1, t2;
    Pair p1 = { vfd, tfd }, p2 = { tfd, vfd };
    pthread_create(&t1, NULL, pump, &p1);
    pthread_create(&t2, NULL, pump, &p2);
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    close(tfd);
    close(vfd);
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 2) return 1;
    uint16_t port = (uint16_t)atoi(argv[1]);
    int lfd = socket(AF_VSOCK, SOCK_STREAM, 0);
    if (lfd < 0) { perror("socket(AF_VSOCK)"); return 1; }
    struct sockaddr_vm sa;
    memset(&sa, 0, sizeof(sa));
    sa.svm_family = AF_VSOCK;
    sa.svm_cid = VMADDR_CID_ANY;
    sa.svm_port = port;
    if (bind(lfd, (struct sockaddr *)&sa, sizeof(sa)) < 0 || listen(lfd, 64) < 0) {
        perror("bind/listen"); return 1;
    }
    for (;;) {
        int cfd = accept(lfd, NULL, NULL);
        if (cfd < 0) continue;
        ConnArg *ca = malloc(sizeof(ConnArg));
        ca->vfd = cfd;
        ca->port = port;
        pthread_t tid;
        pthread_create(&tid, NULL, handle_conn, ca);
        pthread_detach(tid);
    }
}
EOF
gcc -O2 -static /tmp/vsock_tcp.c -lpthread -o /usr/local/bin/vsock-tcp

# Initialize & seed PostgreSQL 17 inside /var/lib/postgresql/data
mkdir -p /var/lib/postgresql/data /run/postgresql
chown -R postgres:postgres /var/lib/postgresql /run/postgresql
su -s /bin/sh postgres -c "initdb -D /var/lib/postgresql/data -U postgres -A trust --no-sync"
cat >> /var/lib/postgresql/data/postgresql.conf << '\''EOF'\''
listen_addresses = '\''127.0.0.1'\''
port = 5432
shared_buffers = 64MB
EOF

su -s /bin/sh postgres -c "pg_ctl -D /var/lib/postgresql/data -l /tmp/pg.log -w start"
su -s /bin/sh postgres -c "psql -U postgres -c \"CREATE TABLE demo_items (id serial PRIMARY KEY, label text); INSERT INTO demo_items (label) VALUES ('\''seeded-from-base'\'');\""
su -s /bin/sh postgres -c "pg_ctl -D /var/lib/postgresql/data -m fast -w stop"
rm -f /tmp/pg.log

# Remove build-only tools to keep image lean
apk del gcc musl-dev linux-headers || true

# Pack live container rootfs into 512 MB ext4 image (excluding virtual mounts & /out)
RF=/tmp/pg_rootfs
mkdir -p "$RF"
for d in bin etc lib sbin usr var run home root; do
  [ -e "/$d" ] && cp -a "/$d" "$RF/"
done
mkdir -p "$RF/proc" "$RF/sys" "$RF/dev" "$RF/tmp" "$RF/mnt"
chmod 1777 "$RF/tmp"

# Minimal PID 1 init that starts lo, vsock-tcp 5432, and PostgreSQL
rm -f "$RF/sbin/init"
cat > "$RF/sbin/init" << '\''EOF'\''
#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mkdir -p /dev/shm /run/postgresql
mount -t tmpfs tmpfs /dev/shm
chown postgres:postgres /run/postgresql
ip link set lo up 2>/dev/null || ifconfig lo 127.0.0.1 up 2>/dev/null || true

/usr/local/bin/vsock-tcp 5432 &
su -s /bin/sh postgres -c "postgres -D /var/lib/postgresql/data" &
PGPID=$!

shutdown_vm() {
  kill -INT "$PGPID" 2>/dev/null || true
  wait "$PGPID" 2>/dev/null || true
  sync
  poweroff -f
}
trap shutdown_vm TERM INT USR2

wait "$PGPID"
sync
poweroff -f
EOF
chmod +x "$RF/sbin/init"

mke2fs -q -d "$RF" -t ext4 -b 4096 -L vmtr-pg /out/pg-rootfs.raw 512M
ls -lh /out/pg-rootfs.raw
'

rm -f "$OUT/pg-base.vmtr" "$OUT/pg-base.vmtr.ctl"
"$BIN" import "$OUT/pg-rootfs.raw" "$OUT/pg-base.vmtr"
"$BIN" mark "$OUT/pg-base.vmtr" seeded
rm -f "$OUT/pg-rootfs.raw"
du -sh "$OUT/pg-base.vmtr"
"$BIN" roots "$OUT/pg-base.vmtr"
