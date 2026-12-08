#!/bin/sh
# examples/postgres/build-pg-image.sh
# Builds an ARM64 Alpine Linux + PostgreSQL base image (guest/pg-base.vmtr)
# pre-seeded with sample data. Requires ZERO guest vsock binaries — port
# forwarding and clean shutdown are handled transparently by initrd's vmtr-agent.
set -e
cd "$(dirname "$0")/../.."
ROOT="$PWD"
OUT="$ROOT/guest"
BIN="$ROOT/.build/release/vm-tr"

[ -x "$BIN" ] || make build
[ -f "$OUT/vmlinuz" ] && [ -f "$OUT/initrd.img" ] || "$ROOT/scripts/make-guest.sh"

docker run --rm --platform linux/arm64 -v "$OUT:/out" alpine:3.21 sh -eux -c '
apk add --no-cache postgresql17 postgresql17-client e2fsprogs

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

# Pack live container rootfs into 512 MB ext4 image
RF=/tmp/pg_rootfs
mkdir -p "$RF"
for d in bin etc lib sbin usr var run home root; do
  [ -e "/$d" ] && cp -a "/$d" "$RF/"
done
mkdir -p "$RF/proc" "$RF/sys" "$RF/dev" "$RF/tmp" "$RF/mnt"
chmod 1777 "$RF/tmp"

# Pure Postgres PID 1 init — zero vsock/port-forwarding code needed!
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
