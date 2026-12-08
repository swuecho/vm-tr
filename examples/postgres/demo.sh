#!/bin/sh
# examples/postgres/demo.sh
# Spins up 3 isolated Linux+PostgreSQL VMs simultaneously from one CoW base image
# (guest/pg-base.vmtr) on localhost:55431, 55432, and 55433.
set -e
cd "$(dirname "$0")/../.."
ROOT="$PWD"
BIN="$ROOT/.build/release/vm-tr"
OUT="$ROOT/guest"

PSQL=$(command -v psql || true)
[ -n "$PSQL" ] || PSQL="/Users/hwu/dev/pgtr-file/build/install/bin/psql"
[ -x "$PSQL" ] || { echo "psql not found in PATH"; exit 1; }
[ -f "$OUT/pg-base.vmtr" ] || "$ROOT/examples/postgres/build-pg-image.sh"

cleanup() {
  for n in a b c; do
    "$BIN" stop "$OUT/pg-$n.vmtr" >/dev/null 2>&1 || true
  done
  wait 2>/dev/null || true
}
trap cleanup EXIT

rm -f "$OUT"/pg-a.vmtr* "$OUT"/pg-b.vmtr* "$OUT"/pg-c.vmtr*

echo "=== 1. Instant CoW branch: 1 base -> 3 isolated Linux+Postgres VMs ==="
"$BIN" branch "$OUT/pg-base.vmtr" "$OUT/pg-a.vmtr" seeded
"$BIN" branch "$OUT/pg-base.vmtr" "$OUT/pg-b.vmtr" seeded
"$BIN" branch "$OUT/pg-base.vmtr" "$OUT/pg-c.vmtr" seeded

echo "=== 2. Boot all 3 Linux+Postgres VMs simultaneously ==="
"$BIN" run "$OUT/pg-a.vmtr" --kernel "$OUT/vmlinuz" --initrd "$OUT/initrd.img" --cpus 2 --memory 384 --headless --port 55431:5432 &
"$BIN" run "$OUT/pg-b.vmtr" --kernel "$OUT/vmlinuz" --initrd "$OUT/initrd.img" --cpus 2 --memory 384 --headless --port 55432:5432 &
"$BIN" run "$OUT/pg-c.vmtr" --kernel "$OUT/vmlinuz" --initrd "$OUT/initrd.img" --cpus 2 --memory 384 --headless --port 55433:5432 &

echo "=== 3. Wait for all 3 PostgreSQL servers to accept connections ==="
for port in 55431 55432 55433; do
  for _ in $(seq 1 50); do
    if "$PSQL" -h 127.0.0.1 -p "$port" -U postgres -Atc "SELECT 1" >/dev/null 2>&1; then
      break
    fi
    sleep 0.2
  done
  "$PSQL" -h 127.0.0.1 -p "$port" -U postgres -Atc "SELECT 'port $port ready: ' || version()" | head -c 90
  echo ""
done

echo "=== 4. Write isolated data to each VM ==="
"$PSQL" -h 127.0.0.1 -p 55431 -U postgres -c "INSERT INTO demo_items (label) VALUES ('only-in-vm-A');" >/dev/null
"$PSQL" -h 127.0.0.1 -p 55432 -U postgres -c "INSERT INTO demo_items (label) VALUES ('only-in-vm-B');" >/dev/null
"$PSQL" -h 127.0.0.1 -p 55433 -U postgres -c "INSERT INTO demo_items (label) VALUES ('only-in-vm-C');" >/dev/null

echo "=== 5. Verify complete isolation across all 3 VMs ==="
for pair in "A:55431" "B:55432" "C:55433"; do
  name=${pair%:*}
  port=${pair#*:}
  rows=$("$PSQL" -h 127.0.0.1 -p "$port" -U postgres -Atc "SELECT string_agg(label, ', ' ORDER BY id) FROM demo_items")
  echo "VM $name (localhost:$port): $rows"
done

echo "=== 6. Stop all 3 VMs cleanly and run fsck ==="
for n in a b c; do
  "$BIN" stop "$OUT/pg-$n.vmtr" >/dev/null
done
wait
for n in a b c; do
  "$BIN" fsck "$OUT/pg-$n.vmtr"
done
echo "DEMO COMPLETE: 3 simultaneous CoW Linux+PostgreSQL VMs verified!"
