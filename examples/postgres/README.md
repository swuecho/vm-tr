# Example: Instant Multi-VM PostgreSQL Branching

This example demonstrates keeping **one pre-seeded Alpine Linux + PostgreSQL 17 base image** (`guest/pg-base.vmtr`) and instantly branching it into **3 isolated PostgreSQL VMs** running side-by-side on `localhost`.

## How It Works

1. **[`build-pg-image.sh`](build-pg-image.sh)** builds an ARM64 Alpine Linux + PostgreSQL 17 ext4 rootfs (~71 MB in `.vmtr`), seeds a sample table (`demo_items`), and marks it `seeded`. No guest-side `vsock` binaries are installed in the rootfs—port forwarding and clean shutdown are handled transparently by `initrd.img`'s built-in `vmtr-agent`.
2. **[`demo.sh`](demo.sh)** CoW-branches `guest/pg-base.vmtr` into 3 independent VMs (`pg-a.vmtr`, `pg-b.vmtr`, `pg-c.vmtr`), boots all 3 simultaneously in `--headless` mode on `localhost:55431`–`55433`, writes different rows to each, verifies isolation, stops all 3 cleanly, and runs `fsck`.

## Prerequisites

- Built `vm-tr` binary (`make build` from repo root)
- Docker / OrbStack (for `build-pg-image.sh` only)
- `psql` client on macOS

## Run It

```bash
./examples/postgres/build-pg-image.sh
./examples/postgres/demo.sh
```

## Example Output (~10s end-to-end)

```text
=== 1. Instant CoW branch: 1 base -> 3 isolated Linux+Postgres VMs ===
branched guest/pg-base.vmtr -> guest/pg-a.vmtr (copy-on-write)
branched guest/pg-base.vmtr -> guest/pg-b.vmtr (copy-on-write)
branched guest/pg-base.vmtr -> guest/pg-c.vmtr (copy-on-write)
=== 2. Boot all 3 Linux+Postgres VMs simultaneously ===
=== 3. Wait for all 3 PostgreSQL servers to accept connections ===
port 55431 ready: PostgreSQL 17.12 on aarch64-alpine-linux-musl
port 55432 ready: PostgreSQL 17.12 on aarch64-alpine-linux-musl
port 55433 ready: PostgreSQL 17.12 on aarch64-alpine-linux-musl
=== 4. Write isolated data to each VM ===
=== 5. Verify complete isolation across all 3 VMs ===
VM A (localhost:55431): seeded-from-base, only-in-vm-A
VM B (localhost:55432): seeded-from-base, only-in-vm-B
VM C (localhost:55433): seeded-from-base, only-in-vm-C
=== 6. Stop all 3 VMs cleanly and run fsck ===
vm-tr: guest stopped cleanly; committed root 4
vm-tr: guest stopped cleanly; committed root 4
vm-tr: guest stopped cleanly; committed root 4
guest/pg-a.vmtr: 4 roots, 10185 blocks (10182 in use, 3 free), 0 problems
guest/pg-b.vmtr: 4 roots, 10185 blocks (10182 in use, 3 free), 0 problems
guest/pg-c.vmtr: 4 roots, 10186 blocks (10183 in use, 3 free), 0 problems
DEMO COMPLETE: 3 simultaneous CoW Linux+PostgreSQL VMs verified!
```
