# vm-tr

Single-file copy-on-write Linux VMs on macOS (`Virtualization.framework` + `vsock`/NBD + C CoW block store).

Inspired by `pgtr-file`, `vm-tr` stores an entire Linux VM disk—plus its immutable snapshot history and optional saved RAM states—inside **one `.vmtr` file**.

## Architecture

```
macOS Host (Swift + Virtualization.framework)        ARM64 Linux Guest
┌───────────────────────────────────────────┐       ┌─────────────────────────┐
│ VZVirtualMachine (Apple Silicon native)   │       │ Linux kernel + initrd   │
│   └─ VZVirtioSocketListener (port 10809) ─┼─vsock─┼─► nbd-client /dev/nbd0  │
│         └─ CVMtr NBD Server (vmtr_nbd.c)  │       │      └─ rootfs (ext4)   │
│               └─ CoW Store (vmtr_store.c) │       └─────────────────────────┘
│                     └─ dev.vmtr (8KB CoW) │
│   └─ Control socket (dev.vmtr.ctl)        │ ◄── vm-tr mark / stop
└───────────────────────────────────────────┘
```

- **No 2-VM cap:** Apple's 2-VM limit applies only to macOS guests; Linux guests have no framework cap.
- **Single-file CoW format (`.vmtr`):** 8 KB blocks, dual alternating CRC-32C headers, 1- or 2-level `VmtrDir` → `VmtrMap` trees, immutable roots, mark-and-sweep `gc` with `F_PUNCHHOLE`, and `fsck`.
- **Live snapshots:** `vm-tr mark dev.vmtr before-upgrade [--with-ram]` pauses the VM, optionally captures `VZVirtualMachine.saveMachineStateTo` into the `.vmtr` root, commits an immutable CoW root, and resumes.
- **Instant branching:** `vm-tr branch dev.vmtr feat.vmtr before-upgrade` uses APFS `clonefile()` + `set-head`.

## Build & Test

```bash
make test    # run C CoW store + NBD loopback tests
make build   # compile Swift + CVMtr release binary and ad-hoc sign with virtualization entitlement
```

## Quick Start

```bash
BIN=.build/release/vm-tr

# Create a sparse 4 GB single-file VM disk (or import an existing raw rootfs image)
$BIN init dev.vmtr --size 4G
# $BIN import rootfs.raw dev.vmtr

# Run with an ARM64 Linux kernel + vsock-NBD initramfs (see scripts/make-guest.sh)
$BIN run dev.vmtr --kernel guest/vmlinuz --initrd guest/initrd.img --cpus 2 --memory 1024

# Forward any guest service port over vsock (repeatable, works headless for multi-VM setups)
$BIN run dev.vmtr --kernel guest/vmlinuz --initrd guest/initrd.img --headless --port 5433:5432
```

## Examples

- **[examples/postgres/](examples/postgres/README.md):** Branch a single seeded Alpine + PostgreSQL `.vmtr` image into 3 isolated Linux VMs and run all 3 side-by-side on `localhost:55431`–`55433` in under a second.

# From another terminal while the VM is running:
$BIN mark dev.vmtr before-apt-upgrade           # fast disk CoW snapshot
$BIN mark dev.vmtr warm-boot --with-ram        # full disk + RAM snapshot
$BIN stop dev.vmtr

# Inspect, rewind, branch, reclaim space, verify, or export back to raw
$BIN roots dev.vmtr
$BIN set-head dev.vmtr before-apt-upgrade
$BIN branch dev.vmtr exp.vmtr before-apt-upgrade
$BIN gc dev.vmtr
$BIN fsck dev.vmtr
$BIN export dev.vmtr /tmp/rootfs.raw before-apt-upgrade
```
