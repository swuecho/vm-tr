/*
 * vmtr_nbd.h — NBD (Network Block Device) fixed-newstyle server over any fd.
 *
 * Designed to serve a VmtrStore over a macOS Virtualization.framework vsock
 * connection (VZVirtioSocketConnection.fileDescriptor) or a local socketpair.
 */
#ifndef VMTR_NBD_H
#define VMTR_NBD_H

#include "vmtr_store.h"

#define VMTR_NBD_DEFAULT_PORT 10809

/*
 * Serves NBD fixed-newstyle protocol on connected `conn_fd` backed by `store`.
 * Blocks until client disconnects (NBD_CMD_DISC / EOF) or error.
 * Does NOT close `conn_fd` (caller owns the fd).
 * Returns 0 on clean disconnect, -1 on protocol/IO error.
 */
int			vmtr_nbd_serve(VmtrStore *store, int conn_fd);

#endif /* VMTR_NBD_H */
