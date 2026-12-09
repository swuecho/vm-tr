# vm-tr

**Single-file copy-on-write Linux VMs on Apple Silicon** — built on macOS `Virtualization.framework`, `vsock`/NBD, VirtioFS, and a lightweight C11 copy-on-write block store.

`vm-tr` stores an entire ARM64 Linux VM disk—along with its immutable snapshot history and optional saved RAM states—inside **one `.vmtr` file**. Nothing a committed root references is ever overwritten:

- **~0.3s cold boot, ~0.13s graceful stop:** Native Apple Silicon virtualization with Linux 6.12, direct `vsock`-to-NBD rootfs, and zero background daemon.
- **Instant CoW branching (`~1 ms`):** Clone a VM into independent branches with `vm-tr branch` (APFS `clonefile()` / Linux `FICLONE`).
- **Built-in time travel:** Commit named snapshots live (`vm-tr mark`), rewind to any earlier root (`vm-tr set-head`), and keep newer roots intact.
- **Zero-Docker OCI image pull:** Pull any `linux/arm64` image directly from Docker Hub / GHCR (`vm-tr pull python:3.12-alpine`) into a bootable `.vmtr` with outbound NAT networking—formatted inside `vm-tr`'s own Linux kernel.
- **Zero-SSH `exec`, `cp`, `--port`, & VirtioFS `--mount`:** Run commands, copy files, forward TCP ports over `vsock`, and mount macOS directories (`--mount ./repo:/work:ro`) with zero extra binaries inside your guest rootfs.
- **No 2-VM cap:** Apple's 2-VM limit applies only to macOS guests; Linux guests have no framework limit (run 10–20+ headless VMs concurrently).
- **Built-in MCP server (`vm-tr mcp`):** Zero-dependency stdio JSON-RPC 2.0 server exposing 11 composable VM tools for AI coding agents.
- **Zero lock-in:** Import any raw ext4 image (`vm-tr import`) or export any historical root back to raw (`vm-tr export`).

---

## Quick Start (Zero Docker Required)

**Requirements:** macOS 14+ on Apple Silicon (`arm64`). No paid Apple Developer certificate is needed—`install.sh` ad-hoc signs `vm-tr` with `com.apple.security.virtualization`.

```bash
# 1. Install the self-contained Apple Silicon release (~13 MB: binary + Linux 6.12 kernel/initrd + Alpine template)
curl -LO https://github.com/swuecho/vm-tr/releases/download/v0.4.0/vm-tr-v0.4.0-darwin-arm64.tar.gz
tar -xzf vm-tr-v0.4.0-darwin-arm64.tar.gz
./vm-tr-v0.4.0-darwin-arm64/install.sh   # installs to ~/.local (override with PREFIX=/usr/local)

# 2. Boot the bundled Alpine template OR pull any linux/arm64 OCI image directly
vm-tr init dev.vmtr --alpine
# or: vm-tr pull python:3.12-alpine py.vmtr

# 3. Boot interactively (~0.3s) with your current directory mounted read-only at /work
vm-tr run dev.vmtr --mount "$PWD:/work:ro"
```

---

## Workflows

### Snapshot, Branch, and Time-Travel

```bash
# While a VM is running (from another terminal):
vm-tr status dev.vmtr
vm-tr mark dev.vmtr before-upgrade           # live CoW disk snapshot
vm-tr mark dev.vmtr warm-state --with-ram    # disk + VZVirtualMachine RAM state
vm-tr stop dev.vmtr                          # ~0.13s graceful stop + commit root

# Inspect history, branch, rewind, reclaim space, verify, or export back to raw:
vm-tr roots dev.vmtr
vm-tr branch dev.vmtr exp.vmtr before-upgrade
vm-tr set-head dev.vmtr before-upgrade
vm-tr drop dev.vmtr 2
vm-tr gc dev.vmtr
vm-tr fsck dev.vmtr
vm-tr export dev.vmtr /tmp/rootfs.raw before-upgrade
```

### Headless Execution, File Copy, Port Forwarding, and VirtioFS

```bash
# Start headless with port forwarding and a shared macOS directory
vm-tr run dev.vmtr --headless --port 8080:80 --mount "$PWD:/work:ro"

# List running VMs, run commands, and copy files over vsock (zero SSH)
vm-tr ps
vm-tr exec dev.vmtr -- ls -la /work
vm-tr cp ./script.sh dev.vmtr:/root/script.sh
vm-tr cp dev.vmtr:/root/output.txt ./output.txt
```

### Built-In MCP Server (`vm-tr mcp`)

Add `vm-tr` directly to Antigravity, Claude Desktop, Claude Code, or Cursor with zero external dependencies:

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

Exposes **11 composable primitives**: `vm_init`, `vm_pull`, `vm_start` (with `ports` and `mounts`), `vm_exec`, `vm_cp`, `vm_mark`, `vm_branch`, `vm_set_head`, `vm_roots`, `vm_status`, and `vm_stop`.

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
│  ├─ VirtioFS (--mount HOST:GUEST[:ro]) ─────┼─virtio─┼─► mount -t virtiofs /work     │
│  ├─ TCP Forwarder (--port HOST:GUEST) ──────┼─vsock──┼─► vmtr-agent (vsock:10810)    │
│  ├─ Exec / File Copy (exec, cp) ────────────┼─vsock──┼─►   ├─► chroot(/proc/1/root)  │
│  └─ Control Socket (dev.vmtr.ctl) ◄─────────┼────────┼─────┴─► fast graceful stop    │
│       ▲                                     │        └───────────────────────────────┘
│       └─ vm-tr status / exec / cp / mark / stop / ps
└─────────────────────────────────────────────┘
```

See **[docs/architecture.md](docs/architecture.md)** for the full `.vmtr` v1 copy-on-write container format (dual CRC-32C headers, `F_FULLFSYNC` commit protocol, lock-free live reads, hole-punching GC) and the `vsock:10810` guest agent protocol.

---

## Examples

- **[examples/postgres/](examples/postgres/README.md):** Pre-seed one Alpine + PostgreSQL 17 `.vmtr` image, CoW-branch it into **3 isolated Linux VMs**, and boot all 3 simultaneously on `localhost:55431`–`55433`.

---

## CLI Reference

| Command | Description |
|---|---|
| `vm-tr init FILE [--size SIZE \| --alpine]` | Create a sparse `.vmtr` disk (`4G` default) or CoW-clone the bundled Alpine template. |
| `vm-tr pull IMAGE [OUT.vmtr] [--size SIZE]` | Pull a `linux/arm64` OCI image from Docker Hub / GHCR directly into a `.vmtr` VM (zero Docker). |
| `vm-tr import RAW.img FILE` | Pack a raw disk image into `.vmtr` (skips zero blocks, marks `imported`). |
| `vm-tr export FILE RAW.img [GEN\|MARK]` | Export the head root (or a specific generation/mark) to a sparse raw image. |
| `vm-tr run FILE [OPTIONS]` | Boot the VM (`--cpus`, `--memory`, `--port H:G`, `--mount HOST:GUEST[:ro]`, `--headless`, `--cmdline`, `--restore-state`, `--kernel`, `--initrd`). |
| `vm-tr exec FILE [--] CMD...` | Execute a command inside a running VM over `vsock` (streams output and propagates exit code). |
| `vm-tr cp SRC DST` | Copy a file between host and running VM over `vsock` (`LOCAL VM.vmtr:GUEST` or `VM.vmtr:GUEST LOCAL`). |
| `vm-tr status FILE` | Show running/stopped state (and PID), head root/mark, root count, and on-disk vs. apparent size. |
| `vm-tr ps [DIR] [-a\|--all]` | List running `.vmtr` VMs in `DIR` (default `.`; pass `-a` to include stopped files). |
| `vm-tr mark FILE NAME [--with-ram]` | Commit a named immutable root (live via control socket if running, or offline). |
| `vm-tr stop FILE` | Gracefully shut down a running VM (~0.13s idle) and commit a final root. |
| `vm-tr roots FILE` | List all kept roots (generation, block, timestamp, live 8 KB pages, marks, head). |
| `vm-tr set-head FILE GEN\|MARK` | Point head to another kept root (newer roots stay in the file). |
| `vm-tr branch SRC DST [GEN\|MARK]` | Instant CoW clone (`clonefile` on APFS / `FICLONE` on Linux) with optional `set-head`. |
| `vm-tr drop FILE GEN\|MARK` | Drop a non-head root and reclaim unreferenced space. |
| `vm-tr gc FILE` | Mark-and-sweep unreachable blocks, punch holes (`F_PUNCHHOLE`), and truncate tail. |
| `vm-tr fsck FILE` | Verify every root's headers, CRCs, directory/map trees, and block accounting. |
| `vm-tr mcp` | Start the built-in stdio JSON-RPC 2.0 MCP server (11 composable VM tools). |

---

## Build From Source

Requires Xcode Command Line Tools (`swift`, `cc`, `codesign`). Docker is only needed if you want to rebuild the guest kernel/initrd yourself via `scripts/make-guest.sh`.

```bash
make test      # C CoW block store + NBD loopback protocol tests
make build     # build .build/release/vm-tr and ad-hoc sign with vm-tr.entitlements
make test-cli  # CLI smoke tests
make dist      # package self-contained release tarball in dist/
```

---

## Repository Layout

```text
Sources/
  CVMtr/            C11 CoW block store (vmtr_store.c), format (vmtr_format.h), NBD server (vmtr_nbd.c)
  vm-tr/            Swift Virtualization.framework VMM (VMM.swift), OCI puller (OCI.swift), MCP (MCP.swift), CLI (main.swift)
scripts/
  make-guest.sh     Builds ARM64 Linux 6.12 kernel, initrd (vsock-nbd, vmtr-agent, virtiofs, virtio_net, mke2fs), and Alpine rootfs
  vmtr_agent.c      Static in-guest vsock:10810 daemon (--port, exec, cp, fast shutdown)
  package-release.sh Packages self-contained macOS arm64 release tarball + install.sh
docs/
  architecture.md   System architecture, .vmtr v1 CoW format, boot flow, and vsock agent protocol
examples/
  postgres/         Multi-VM PostgreSQL CoW branching demo (3 simultaneous VMs)
Tests/
  test_vmtr.c       C unit & integration tests (CoW isolation, GC, fsck, NBD loopback)
Formula/
  vm-tr.rb          Homebrew formula
```

---

## Limitations

- **macOS Apple Silicon host only** (uses `Virtualization.framework`; the C `.vmtr` format and NBD server are POSIX-portable to Linux/KVM).
- **ARM64 Linux guests only** (x86_64 guest kernels are not supported by Apple Silicon `Virtualization.framework`).
- **RAM snapshots (`--with-ram`)** require matching CPU/memory/device flags on `--restore-state`; for most workflows, cold-booting a branched `.vmtr` (~0.3s) is simpler and already near-instant.

## License

[MIT](LICENSE)
