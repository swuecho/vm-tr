# CLI Reference & Guides

## CLI Reference

| Command | Description |
|---|---|
| `vm-tr init FILE [--size SIZE \| --alpine]` | Create a sparse `.vmtr` disk (`4G` default) or CoW-clone the bundled Alpine template. |
| `vm-tr pull IMAGE [OUT.vmtr] [--size SIZE]` | Pull a `linux/arm64` OCI image from Docker Hub / GHCR directly into a `.vmtr` VM (zero Docker). Downloads are checked against their digests; zstd-compressed layers need the `zstd` command (`brew install zstd`). |
| `vm-tr import RAW.img FILE` | Pack a raw disk image into `.vmtr` (skips zero blocks, marks `imported`). |
| `vm-tr export FILE RAW.img [GEN\|MARK]` | Export the head root (or a specific generation/mark) to a sparse raw image. |
| `vm-tr run FILE [OPTIONS]` | Boot the VM (`--cpus`, `--memory`, `--port H:G`, `--mount HOST:GUEST[:ro]`, `--headless`, `--host-loopback`, `--mac`, `--stop-timeout`, `--cmdline`, `--restore-state`, `--kernel`, `--initrd`). |
| `vm-tr run [FILE] --disk RAW.img[:ro]...` | Attach raw images as virtio disks, with or without a `.vmtr` file (see [Raw Disks](#raw-disks-and-your-own-init)). |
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
| `vm-tr ui [DIR] [--port PORT] [--no-open]` | Open a local web page that shows the VMs in `DIR` running (see [Web UI](#web-ui)). |

---

## Detailed Workflows

### Snapshot, Branch, and Time-Travel

```bash
# While a VM is running (from another terminal):
vm-tr status dev.vmtr
vm-tr mark dev.vmtr before-upgrade           # live CoW disk snapshot (the guest syncs first)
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

### Headless Execution, Port Forwarding, File Copy, and VirtioFS

```bash
# Start headless with port forwarding and a shared macOS directory
vm-tr run dev.vmtr --headless --port 8080:80 --mount "$PWD:/work:ro"

# List running VMs, run commands, and copy files over vsock (zero SSH)
vm-tr ps
vm-tr exec dev.vmtr -- ls -la /work
vm-tr cp ./script.sh dev.vmtr:/root/script.sh
vm-tr cp dev.vmtr:/root/output.txt ./output.txt
```

### Raw Disks and Your Own Init

`--disk RAW.img[:ro]` (repeatable) attaches a raw image as it is, with no conversion: `/dev/vda`, `/dev/vdb`, … in
order. A guest flush reaches the drive (`F_FULLFSYNC`). `mark` and the other `.vmtr`
commands leave these images alone. Without a `.vmtr` FILE the first disk is the root:

```bash
vm-tr run --disk rootfs.raw --headless        # stop it with SIGTERM: there is no FILE.ctl control socket
```

`--init SCRIPT` runs a script of yours, from a `--mount`, as PID 1 in the initrd instead of booting a root. It mounts
what it needs (`virtio_blk`, `ext4`, `overlay` and `virtiofs` are loaded, busybox is `/bin/busybox`) and powers off:

```bash
vm-tr run --disk os.raw:ro --disk data.raw --mount "$PWD/ctl:/ctl" --init /ctl/init.sh
```

| Option | |
|---|---|
| `--stop-timeout SECONDS` | How long a stop may take before the VM is cut off (default 3; 0: no limit). With `--init`, the script gets the `SIGTERM` and powers off itself; otherwise the agent powers off after at most 2 s. |
| `--host-loopback` | `10.0.2.2` in the guest is this Mac's `127.0.0.1`, any TCP port. Off by default: it opens the Mac's local services to the guest. |
| `--mac ADDR` | A fixed MAC address, so the guest keeps its IP address. By default each boot gets a new one, and macOS holds each lease for a day. |

---

## Web UI

```bash
vm-tr ui ~/vms        # the .vmtr files in ~/vms, on http://127.0.0.1:7070
```

The page shows each VM's console (boot log included), CPU, memory, network, processes and snapshots, and can create, start, stop, snapshot, branch, rewind and delete VMs. Deleting moves the `.vmtr` file to the Trash.

- **Consoles:** a VM started from the page has its console there, a terminal you can type in. A VM started elsewhere keeps its console in that terminal; the page shows its usage and runs single commands in it.
- **Not listed:** VMs run only from raw disks (`vm-tr run --disk`), which have no control socket.
- **Lifetime:** Ctrl-C stops the UI and, gracefully, the VMs started from it. VMs started elsewhere keep running.
- **Access:** the server listens on `127.0.0.1` only, and its API needs the random token in the link it prints. Anyone with that link can run commands in your VMs.
- **In the guest:** usage is read with `sh` and `cat` over the agent, so images without them show no figures.

## Mac App

```bash
make app                                       # builds dist/vm-tr.app
open dist/vm-tr.app                            # then choose a folder of .vmtr files
open -n dist/vm-tr.app --args -folder ~/vms    # or name it; the app remembers the last one
```

The app does what the web page does, in a native window. Both use the same engine (`Sources/VmtrHost`), and both can have the same folder open; a VM's console is in the one that started it.

- **Contents:** the app carries its own signed `vm-tr`, and the guest kernel, initrd and Alpine template if `guest/` has them. Otherwise it uses the ones `install.sh` installed.
- **Lifetime:** quitting stops, gracefully, the VMs started from the app, after asking.
- **Dependency:** the app is a package of its own (`app/`) because its terminal is [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) (MIT). The `vm-tr` command still builds without dependencies.
- **Signature:** the build is signed ad hoc, for the Mac that built it. Giving it to others needs a Developer ID signature and notarization.

---

## Built-In MCP Server (`vm-tr mcp`)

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

## Build From Source

Requires Xcode Command Line Tools (`swift`, `cc`, `codesign`). Docker is only needed if you want to rebuild the guest kernel/initrd yourself via `scripts/make-guest.sh`.

```bash
make test      # C CoW block store + NBD loopback protocol tests
make build     # build .build/release/vm-tr and ad-hoc sign with vm-tr.entitlements
make test-cli  # CLI smoke tests
make test-pull # pulls from a local registry and checks the result in VMs (needs guest/)
make test-boot # commands and copies sent while VMs boot (needs guest/)
make dist      # package self-contained release tarball in dist/
```

### Repository Layout

```text
Sources/
  CVMtr/             C11 CoW block store (vmtr_store.c), format (vmtr_format.h), NBD server (vmtr_nbd.c)
  vm-tr/             Swift Virtualization.framework VMM (VMM.swift), OCI puller (OCI.swift), MCP (MCP.swift), CLI (main.swift)
scripts/
  make-guest.sh      Builds ARM64 Linux 6.12 kernel, initrd (vsock-nbd, vmtr-agent, virtiofs, virtio_net, mke2fs), and Alpine rootfs
  vmtr_agent.c       Static in-guest vsock:10810 daemon (--port, exec, cp, fast shutdown)
  package-release.sh Packages self-contained macOS arm64 release tarball + install.sh
docs/
  architecture.md    System architecture, .vmtr v1 CoW format, boot flow, and vsock agent protocol
  cli-reference.md   Full CLI reference, workflows, MCP server config, and build instructions
examples/
  postgres/          Multi-VM PostgreSQL CoW branching demo (3 simultaneous VMs)
Tests/
  test_vmtr.c        C unit & integration tests (CoW isolation, GC, fsck, NBD loopback)
  test_pull.py       Image pull tests against a local registry
  test_boot.py       exec and cp while a VM boots
Formula/
  vm-tr.rb           Homebrew formula
```
