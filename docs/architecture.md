# vm-tr Architecture & On-Disk Format

This document covers `vm-tr`'s virtualization architecture, `vsock` guest agent protocol, and `.vmtr` v1 copy-on-write container format.

---

## System Architecture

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

### Boot Flow (~0.3s Cold Boot)
1. `VMM.swift` opens the `.vmtr` file (acquiring an exclusive `flock`), starts the local Unix control socket (`<file>.ctl`), binds any `--port` TCP listeners, attaches any `--mount` VirtioFS shares, and starts `VZVirtualMachine`.
2. Inside `initrd.img`, `/init` loads `virtio-rng`, `virtio_console`, `virtio_blk`, `overlay`, `vmw_vsock_virtio_transport`, `nbd`, `ext4`, and `virtiofs`.
3. `/sbin/vmtr-agent` daemonizes on `AF_VSOCK` port `10810`.
4. `/sbin/vsock-nbd` connects to host `vsock:10809`, performs the NBD fixed-newstyle handshake (`NBD_OPT_GO`), and attaches `/dev/nbd0`.
5. `/init` mounts `/dev/nbd0` on `/newroot`, mounts any `vmtr.mount=TAG:PATH` VirtioFS shares from `/proc/cmdline`, and calls `exec switch_root /newroot /sbin/init`.

Without a `.vmtr` file steps 4 and 5 use `/dev/vda` (`vmtr.root=`), the first `--disk`. With `--init` (`vmtr.init=`), `/init` mounts the shares and `exec`s that script instead of step 5.

---

## On-Disk Format (`.vmtr` v1)

Inspired by [`pgtr-file`](https://github.com/swuecho/pgtr-file):

- **8 KB blocks** addressed by 32-bit block numbers (up to 32 TB per file).
- **Dual alternating header slots (blocks 0 & 1)** sealed with hardware-accelerated CRC-32C; the valid slot with the higher sequence number wins.
- **Immutable roots (`VmtrRoot`):** Each root points to a 1-level (`<= 32 GB`) or 2-level (`<= 64 TB`) `VmtrDir` → `VmtrMap` → 8 KB page tree and an optional `VmtrStream` holding saved `VZVirtualMachine` RAM state.
- **Copy-on-write generations:** After each save of the header, the first write to a logical block allocates another physical block; later writes overwrite that block in place. Nothing referenced by any kept root or by either header slot is ever overwritten.
- **Autosaves:** A guest flush (`fsync`, `sync`) saves the block map as an autosave root before it is answered, and a running VM also autosaves when the guest pauses writing, at least every second. The next save replaces the autosave root and its blocks are reused two saves later, so autosaves add neither roots nor growing files. If `vm-tr` is killed, the VM starts again from the last one, which `vm-tr roots` then lists as `autosave`. Guest initrds up to 0.5.1 send no flushes: with them, a crash can lose up to about the last second, also after a `sync`.
- **Crash-safe commits:** New data/map/dir/root/root-list blocks are flushed with `F_FULLFSYNC` on macOS before atomically flipping the active header slot and flushing again.
- **Lock-free live reads:** `vm-tr roots` and `vm-tr status` read the dual CRC-32C headers and immutable root list without blocking on the running VM's `LOCK_EX`.
- **Hole-punching GC:** `vm-tr drop` and `vm-tr gc` mark-and-sweep all blocks reachable from kept roots, punch holes (`F_PUNCHHOLE` on APFS / `FALLOC_FL_PUNCH_HOLE` on Linux), and truncate trailing free blocks. A file with damaged metadata is left as it is.

---

## Guest Agent Protocol (`vsock:10810`)

`vmtr-agent` (`scripts/vmtr_agent.c`) speaks a minimal 4-byte framed binary protocol:

| Opcode | Header | Behavior |
|---|---|---|
| `0x01` `CMD_TCP_CONNECT` | `[0x01, 0x00, port_hi, port_lo]` | Connects to guest `127.0.0.1:port` (or `::1`), replies `0x00`/`0x01`, then relays bidirectionally with `poll()`. |
| `0x02` `CMD_SHUTDOWN` | `[0x02, 0x00, 0x00, 0x00]` | Replies `0x00`, sends `SIGTERM` to PID 1, polls `/proc` in 50 ms slices until active user processes drain (up to 2s), then `sync()` + `reboot(RB_POWER_OFF)`. |
| `0x03` `CMD_PING` | `[0x03, 0x00, 0x00, 0x00]` | Replies `0x00`. |
| `0x04` `CMD_EXEC` | `[0x04, 0x00, len_hi, len_lo]` | Reads `len`-byte shell command, forks + `chroot("/proc/1/root")`, runs `/bin/sh -c`, streams `[0x01, hi, lo] + bytes`, ends with `[0x00, exit_code, 0x00]`. |
| `0x05` `CMD_WRITE_FILE` | `[0x05, 0x00, plen_hi, plen_lo]` | Reads `plen`-byte path + 8-byte BE size + raw bytes, writes inside `/proc/1/root` (creating parent dirs), `fsync`s, replies `0x00`/`0x01`. |
| `0x06` `CMD_READ_FILE` | `[0x06, 0x00, plen_hi, plen_lo]` | Reads `plen`-byte path inside `/proc/1/root`, replies `0x00` + 8-byte BE size + raw bytes, or `0x01`. |
| `0x07` `CMD_TCP_FRAMED` | `[0x07, 0x00, port_hi, port_lo]` | Like `0x01`, but each relayed chunk is preceded by its length (4 bytes, BE) and length 0 ends a direction. `--port` and `--host-loopback` use it, so the end of a stream does not depend on a vsock half-close. |
| `0x08` `CMD_SET_CLOCK` | `[0x08, 0x00, 0x00, 0x00]` | Reads 8 bytes (BE ns since 1970) and sets the clock. The host sends it every 10 s and right after a wake. |

The agent starts before the root disk is mounted (step 3 above), so `0x04`, `0x05` and `0x06` wait until PID 1 has switched to it, at most 25 s. With `--init` there is no switch, and they run at once in the initrd.

`[0x02, 0x01, 0x00, 0x00]` only sends `SIGTERM` to PID 1, which powers off itself (`--init`).

With `--host-loopback` the agent also takes the guest's TCP connections to `10.0.2.2` (a BPF `sk_lookup` program hands it
every port) and passes each to the host on `vsock:10811`, with a `0x07` header; the host connects to its `127.0.0.1`.
