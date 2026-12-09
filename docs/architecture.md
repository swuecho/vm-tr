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
2. Inside `initrd.img`, `/init` loads `virtio_console`, `vmw_vsock_virtio_transport`, `nbd`, `ext4`, and `virtiofs`.
3. `/sbin/vmtr-agent` daemonizes on `AF_VSOCK` port `10810`.
4. `/sbin/vsock-nbd` connects to host `vsock:10809`, performs the NBD fixed-newstyle handshake (`NBD_OPT_GO`), and attaches `/dev/nbd0`.
5. `/init` mounts `/dev/nbd0` on `/newroot`, mounts any `vmtr.mount=TAG:PATH` VirtioFS shares from `/proc/cmdline`, and calls `exec switch_root /newroot /sbin/init`.

---

## On-Disk Format (`.vmtr` v1)

Inspired by [`pgtr-file`](https://github.com/swuecho/pgtr-file):

- **8 KB blocks** addressed by 32-bit block numbers (up to 32 TB per file).
- **Dual alternating header slots (blocks 0 & 1)** sealed with hardware-accelerated CRC-32C; the valid slot with the higher sequence number wins.
- **Immutable roots (`VmtrRoot`):** Each root points to a 1-level (`<= 32 GB`) or 2-level (`<= 64 TB`) `VmtrDir` → `VmtrMap` → 8 KB page tree and an optional `VmtrStream` holding saved `VZVirtualMachine` RAM state.
- **Copy-on-write generations:** Between commits, the first write to a logical block allocates a fresh physical block; subsequent writes in the same generation overwrite that block in place. Nothing referenced by any kept root is ever overwritten.
- **Crash-safe commits:** New data/map/dir/root/root-list blocks are flushed with `F_FULLFSYNC` on macOS before atomically flipping the active header slot and flushing again.
- **Lock-free live reads:** `vm-tr roots` and `vm-tr status` read the dual CRC-32C headers and immutable root list without blocking on the running VM's `LOCK_EX`.
- **Hole-punching GC:** `vm-tr drop` and `vm-tr gc` mark-and-sweep all blocks reachable from kept roots, punch holes (`F_PUNCHHOLE` on APFS / `FALLOC_FL_PUNCH_HOLE` on Linux), and truncate trailing free blocks.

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
