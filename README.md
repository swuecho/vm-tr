# vm-tr

**Single-file copy-on-write Linux VMs on Apple Silicon** — built on macOS `Virtualization.framework`, `vsock`/NBD, VirtioFS, and a C11 copy-on-write block store.

`vm-tr` stores an entire ARM64 Linux VM disk—along with its immutable snapshot history and optional saved RAM states—inside **one `.vmtr` file**:

- **~0.3s cold boot, ~0.13s stop:** Native Apple Silicon Linux 6.12 VMs with zero background daemon and no 2-VM cap.
- **Instant branching & time travel:** Clone a VM in ~1 ms (`branch` via APFS `clonefile`), snapshot live (`mark`), and rewind (`set-head`) without losing newer roots.
- **Zero-Docker OCI pull:** Pull any `linux/arm64` image from Docker Hub / GHCR (`vm-tr pull python:3.12-alpine`) directly into a bootable `.vmtr` with outbound NAT networking.
- **Zero-SSH control & sharing:** `exec`, `cp`, `--port HOST:GUEST` over `vsock`, VirtioFS `--mount ./repo:/work:ro`, and a built-in stdio MCP server (`vm-tr mcp`).

---

## Try in 3 Commands

Requires **macOS 14+ on Apple Silicon** (`arm64`). Zero Docker and no paid Apple Developer certificate needed (~13 MB self-contained release):

```bash
curl -LO https://github.com/swuecho/vm-tr/releases/download/v0.5.0/vm-tr-v0.5.0-darwin-arm64.tar.gz
tar -xzf vm-tr-v0.5.0-darwin-arm64.tar.gz && ./vm-tr-v0.5.0-darwin-arm64/install.sh
vm-tr pull python:3.12-alpine py.vmtr && vm-tr run py.vmtr --mount "$PWD:/work:ro"
```

*(Or boot the bundled Alpine template instantly with `vm-tr init dev.vmtr --alpine && vm-tr run dev.vmtr`.)*

### Snapshot, Branch, & Rewind

```bash
vm-tr mark py.vmtr clean              # live CoW snapshot (add --with-ram for RAM state)
vm-tr branch py.vmtr exp.vmtr clean   # ~1 ms APFS CoW clone
vm-tr exec py.vmtr -- python3 --version
vm-tr stop py.vmtr && vm-tr set-head py.vmtr clean
```

### See It Running

```bash
vm-tr ui                              # live consoles, usage and snapshots in your browser
make app && open dist/vm-tr.app       # the same as a Mac app (from a checkout)
```

---

## Documentation

| Document | Description |
|---|---|
| [docs/cli-reference.md](docs/cli-reference.md) | Complete CLI reference, headless/VirtioFS workflows, MCP server (`vm-tr mcp`), and build-from-source guide |
| [docs/architecture.md](docs/architecture.md) | Architecture diagram, `.vmtr` v1 CoW container format, boot flow, and `vsock:10810` guest agent protocol |
| [examples/postgres/README.md](examples/postgres/README.md) | CoW-branching 3 simultaneous PostgreSQL 17 Linux VMs from one base `.vmtr` image |

---

## Limitations

- **macOS Apple Silicon host & ARM64 Linux guests only** (`Virtualization.framework`; the C `.vmtr` format and NBD server are POSIX-portable to Linux/KVM).
- **RAM snapshots (`--with-ram`)** require matching CPU/memory/device flags on `--restore-state`; for most workflows, cold-booting a branched `.vmtr` (~0.3s) is simpler.

## License

[MIT](LICENSE)
