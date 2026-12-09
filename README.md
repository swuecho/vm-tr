# vm-tr

**Single-file copy-on-write Linux VMs on Apple Silicon** — built on macOS `Virtualization.framework`, `vsock`/NBD, and a lightweight C copy-on-write block store.

`vm-tr` stores an entire ARM64 Linux VM disk—along with its immutable snapshot history and optional saved RAM states—inside **one `.vmtr` file**. Nothing a committed root references is ever overwritten, giving you:

- **Sub-second cold boot (~0.3s):** Native Apple Silicon virtualization with a minimal Linux 6.12 kernel and direct `vsock`-to-NBD rootfs.
- **Instant copy-on-write branching:** Clone a VM into independent branches in milliseconds (`vm-tr branch`, using APFS `clonefile()`).
- **Built-in time travel:** Take named snapshots (`vm-tr mark`), rewind to any earlier root (`vm-tr set-head`), and keep newer roots intact.
- **No 2-VM cap:** Apple's 2-VM limit applies only to macOS guests; Linux guests have no framework limit (run 10–20+ headless VMs concurrently).
- **Transparent port forwarding, zero-SSH `exec`/`cp`, & fast shutdown:** A tiny static `vmtr-agent` baked into `initrd.img` handles `--port HOST:GUEST` forwarding, `vm-tr exec` / `vm-tr cp` over `vsock`, and fast graceful `vm-tr stop`—zero extra binaries required inside your guest rootfs.
- **Host directory sharing (`--mount`):** Share any macOS directory into the guest via Apple's native VirtioFS (`--mount ./repo:/work` or `:ro`), auto-mounted before `/sbin/init`.
- **Zero-Docker OCI image pull (`vm-tr pull`):** Pull any `linux/arm64` image directly from Docker Hub / GHCR (`vm-tr pull python:3.12-alpine`) into a bootable `.vmtr` file with outbound NAT networking—no Docker required.
- **Zero lock-in:** Import any raw ext4 disk image (`vm-tr import`) and export any root back to raw (`vm-tr export`).

---

## Architecture

```text
macOS Host (Swift + Virtualization.framework)           ARM64 Linux Guest
┌─────────────────────────────────────────────┐        ┌───────────────────────────────┐
│ VZVirtualMachine (Apple Silicon native)     │        │ Linux 6.12 kernel + initrd    │
│  ├─ VZVirtioSocketListener (vsock:10809) ───┼─vsock──┼─► vsock-nbd ──► /dev/nbd0     │
│  │    └─ CVMtr NBD Server (vmtr_nbd.c)      │        │                   └─ ext4 /   │
│  │         └─ CoW Store (vmtr_store.c)      │        │                               │
│  │              └─ dev.vmtr (8 KB CoW)      │        │                               │
│  ├─ TCP Forwarder (--port HOST:GUEST) ──────┼─vsock──┼─► vmtr-agent (vsock:10810)    │
│  │                                          │        │     ├─► 127.0.0.1:GUEST       │
│  └─ Control Socket (dev.vmtr.ctl) ◄─────────┼────────┼─────┴─► graceful shutdown     │
│       ▲                                     │        └───────────────────────────────┘
│       └─ vm-tr mark / stop                  │
└─────────────────────────────────────────────┘
```

---

## Requirements

- **macOS 14+** on **Apple Silicon** (`arm64`)
- **Xcode Command Line Tools** (`swift`, `cc`, `codesign`)
- **Docker** (e.g. OrbStack / Docker Desktop, optional) — only needed to run `scripts/make-guest.sh` or `docs/
  architecture.md   System architecture, .vmtr v1 CoW format, boot flow, and vsock agent protocol
examples/postgres/build-pg-image.sh`

---

## Install (Zero Docker Required)

Download the latest Apple Silicon release tarball (includes `vm-tr` + prebuilt Linux 6.12 `vmlinuz`, `initrd.img`, and `alpine.vmtr` template):

```bash
tar -xzf vm-tr-v0.3.0-darwin-arm64.tar.gz
./vm-tr-v0.3.0-darwin-arm64/install.sh   # installs to ~/.local (override with PREFIX=/usr/local)
```

Then boot a fresh Alpine Linux VM or pull any ARM64 OCI image (zero Docker):

```bash
vm-tr init dev.vmtr --alpine          # instant CoW clone of the bundled Alpine template
vm-tr pull python:3.12-alpine py.vmtr # or pull any Docker Hub / GHCR arm64 image directly
vm-tr run py.vmtr                     # auto-discovers bundled vmlinuz & initrd (~0.3s boot)
```

Or build from source:

```bash
make test      # run C CoW block store + NBD loopback protocol tests
make build     # build release binary (.build/release/vm-tr) and ad-hoc sign with virtualization entitlement
make test-cli  # run CLI smoke tests
make dist      # build release tarball in dist/
```

No paid Apple Developer certificate is required—`make build` (and `install.sh`) ad-hoc signs `vm-tr` with `com.apple.security.virtualization`.

---

## Quick Start (From Source)

### 1. Build the Alpine Linux guest kernel & initrd

```bash
./scripts/make-guest.sh
# Produces: guest/vmlinuz, guest/initrd.img, guest/rootfs.raw
```

### 2. Import into a single `.vmtr` file and boot

```bash
BIN=.build/release/vm-tr

# Import the 256 MB ext4 rootfs (~1.5 MB sparse on disk)
$BIN import guest/rootfs.raw guest/alpine.vmtr

# Boot into an interactive Linux shell (~0.3s; auto-discovers guest/vmlinuz & guest/initrd.img)
$BIN run guest/alpine.vmtr --cpus 2 --memory 512
```

### 3. Snapshot, branch, rewind, and verify

```bash
# While a VM is running (from another terminal):
$BIN mark guest/alpine.vmtr before-upgrade           # fast CoW disk snapshot
$BIN mark guest/alpine.vmtr warm-state --with-ram    # disk + VZVirtualMachine RAM state
$BIN stop guest/alpine.vmtr                          # clean shutdown + commit root

# Inspect history, branch, rewind, reclaim space, verify, or export back to raw:
$BIN roots guest/alpine.vmtr
$BIN branch guest/alpine.vmtr guest/exp.vmtr before-upgrade
$BIN set-head guest/alpine.vmtr before-upgrade
$BIN drop guest/alpine.vmtr 2
$BIN gc guest/alpine.vmtr
$BIN fsck guest/alpine.vmtr
$BIN export guest/alpine.vmtr /tmp/rootfs.raw before-upgrade
```

### 4. Headless multi-VM port forwarding

Forward any guest service port on `127.0.0.1` over `vsock` (repeatable):

```bash
$BIN run guest/app.vmtr \
  --kernel guest/vmlinuz --initrd guest/initrd.img \
  --cpus 2 --memory 512 --headless \
  --port 5433:5432 --port 8080:80
```

### 5. Zero-SSH `exec`, `cp`, and VirtioFS `--mount`

Run commands, copy files over `vsock`, or mount host directories via VirtioFS (zero SSH):

```bash
# Boot headless with a host directory mounted at /work
vm-tr run dev.vmtr --headless --mount "$PWD:/work:ro"

# Run commands and copy files in/out over vsock
vm-tr exec dev.vmtr -- ls -la /work
vm-tr cp ./script.sh dev.vmtr:/root/script.sh
vm-tr cp dev.vmtr:/root/output.txt ./output.txt
```

### 6. Built-In MCP Server for AI Coding Agents (`vm-tr mcp`)

`vm-tr` ships a zero-dependency stdio JSON-RPC 2.0 MCP server right inside the binary. Add it to Antigravity, Claude Desktop, Claude Code, or Cursor:

```json
{
  "mcpServers": {
    "vm-tr": {
      "command": "vm-tr",
      "args": ["mcp"]
    }
  }
}
```

Exposes 10 composable primitives: `vm_init`, `vm_start` (with `--port` and `--mount`), `vm_exec`, `vm_cp`, `vm_mark`, `vm_branch`, `vm_set_head`, `vm_roots`, `vm_status`, and `vm_stop`.

---

## Examples

- **[docs/
  architecture.md   System architecture, .vmtr v1 CoW format, boot flow, and vsock agent protocol
examples/postgres/](docs/
  architecture.md   System architecture, .vmtr v1 CoW format, boot flow, and vsock agent protocol
examples/postgres/README.md):** Pre-seed one Alpine + PostgreSQL 17 `.vmtr` image, CoW-branch it into **3 isolated Linux VMs**, and boot all 3 simultaneously on `localhost:55431`–`55433` (~10 seconds end-to-end).

---

## CLI Reference

| Command | Description |
|---|---|
| `vm-tr init FILE [--size SIZE \| --alpine]` | Create a new empty sparse `.vmtr` disk image (`4G` default) or CoW-clone the bundled Alpine template. |
| `vm-tr pull IMAGE [OUT.vmtr] [--size SIZE]` | Pull a `linux/arm64` OCI image from Docker Hub / GHCR directly into a `.vmtr` VM (zero Docker). |
| `vm-tr import RAW.img FILE` | Pack a raw disk image into `.vmtr` (skips zero blocks, marks `imported`). |
| `vm-tr export FILE RAW.img [GEN\|MARK]` | Export the head root (or a specific generation/mark) to a sparse raw image. |
| `vm-tr run FILE [OPTIONS]` | Boot the VM (auto-discovers bundled `--kernel`/`--initrd`; supports `--cpus`, `--memory`, `--port H:G`, `--mount HOST:GUEST[:ro]`, `--headless`, `--cmdline`, `--restore-state`). |
| `vm-tr exec FILE [--] CMD...` | Execute a command inside a running VM over `vsock` (streams output and propagates exit code, zero SSH). |
| `vm-tr cp SRC DST` | Copy a file between host and running VM over `vsock` (`LOCAL VM.vmtr:GUEST` or `VM.vmtr:GUEST LOCAL`). |
| `vm-tr status FILE` | Show running/stopped state (and PID), head root/mark, root count, and on-disk vs. apparent size. |
| `vm-tr ps [DIR] [-a\|--all]` | List running `.vmtr` VMs in `DIR` (default `.`; pass `-a` to include stopped `.vmtr` files). |
| `vm-tr mark FILE NAME [--with-ram]` | Commit a named immutable root (live via control socket if running, or offline). |
| `vm-tr stop FILE` | Gracefully shut down a running VM and commit a final root. |
| `vm-tr roots FILE` | List all kept roots (generation, block, timestamp, live 8 KB pages, marks, head). |
| `vm-tr set-head FILE GEN\|MARK` | Point head to another kept root (newer roots stay in the file). |
| `vm-tr branch SRC DST [GEN\|MARK]` | Instant CoW clone (`clonefile` on APFS / `FICLONE` on Linux) with optional `set-head`. |
| `vm-tr drop FILE GEN\|MARK` | Drop a non-head root and reclaim unreferenced space. |
| `vm-tr gc FILE` | Mark-and-sweep unreachable blocks, punch holes (`F_PUNCHHOLE`), and truncate tail. |
| `vm-tr fsck FILE` | Verify every root's headers, CRCs, directory/map trees, and block accounting. |
| `vm-tr mcp` | Start the built-in stdio JSON-RPC 2.0 MCP server (10 composable VM tools for AI agents). |

---

## On-Disk Format & Internals

See **[docs/architecture.md](docs/architecture.md)** for the full system architecture, `.vmtr` v1 copy-on-write container format, boot flow, and `vsock:10810` guest agent protocol.

---

## Repository Layout

```text
Sources/
  CVMtr/            C11 CoW block store (vmtr_store.c), format (vmtr_format.h), and NBD server (vmtr_nbd.c)
  vm-tr/            Swift Virtualization.framework VMM (VMM.swift) and CLI (main.swift)
scripts/
  make-guest.sh     Builds ARM64 Linux 6.12 kernel, initrd (with vsock-nbd + vmtr-agent), and Alpine rootfs
  vmtr_agent.c      Static in-guest daemon for transparent --port forwarding and graceful shutdown
docs/
  architecture.md   System architecture, .vmtr v1 CoW format, boot flow, and vsock agent protocol
examples/
  postgres/         Multi-VM PostgreSQL CoW branching demo (3 simultaneous VMs)
Tests/
  test_vmtr.c       C unit & integration tests (CoW isolation, GC, fsck, NBD loopback)
vm-tr.entitlements  com.apple.security.virtualization entitlement for ad-hoc codesigning
```

---

## Limitations

- **macOS Apple Silicon host only** (uses `Virtualization.framework`; the C `.vmtr` format and NBD server are POSIX-portable to Linux/KVM).
- **ARM64 Linux guests only** (x86_64 guest kernels are not supported by Apple Silicon `Virtualization.framework`).
- **RAM snapshots (`--with-ram`)** require matching CPU/memory/device flags on `--restore-state`; for most workflows, cold-booting a branched `.vmtr` (~0.3s) is simpler and already near-instant.
