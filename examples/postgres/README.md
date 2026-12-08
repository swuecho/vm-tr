# Example: Instant Multi-VM PostgreSQL Branching with `vm-tr`

This example shows how to use `vm-tr` to keep one pre-seeded Linux + PostgreSQL base image (`guest/pg-base.vmtr`) and instantly spin up multiple isolated PostgreSQL VMs side-by-side on `localhost`.

## How It Works

1. **`build-pg-image.sh`** creates an ARM64 Alpine Linux + PostgreSQL 17 rootfs, initializes and seeds a sample table (`demo_items`), and imports it into `guest/pg-base.vmtr` with mark `seeded`. Zero guest-side port-forwarding binaries are needed—`--port` forwarding and graceful `vm-tr stop` shutdown are handled transparently by `initrd`'s built-in `vmtr-agent`.
2. **`demo.sh`** branches `guest/pg-base.vmtr` into 3 APFS CoW clones (`pg-a.vmtr`, `pg-b.vmtr`, `pg-c.vmtr`), boots all 3 Linux VMs simultaneously in `--headless` mode with `--port 55431:5432`, `--port 55432:5432`, and `--port 55433:5432`, writes different rows to each, verifies isolation, stops them cleanly, and runs `fsck`.

## Run It

```bash
./examples/postgres/build-pg-image.sh
./examples/postgres/demo.sh
```
