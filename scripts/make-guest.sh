#!/bin/sh
# scripts/make-guest.sh — reference initramfs /init script for booting Linux
# rootfs over vsock port 10809 -> /dev/nbd0 backed by vm-tr on macOS.
#
# Inside your ARM64 Linux initramfs (with nbd.ko, vsock.ko, vmw_vsock_virtio_transport.ko,
# busybox, nbd-client, and socat), /init does:
#
#   #!/bin/sh
#   mount -t proc proc /proc
#   mount -t sysfs sysfs /sys
#   mount -t devtmpfs devtmpfs /dev
#   modprobe nbd max_part=8
#   modprobe vmw_vsock_virtio_transport
#   # Bridge host vsock CID 2, port 10809 to a local Unix socket for nbd-client
#   socat UNIX-LISTEN:/run/vmtr.sock,fork VSOCK-CONNECT:2:10809 &
#   sleep 0.2
#   nbd-client -unix /run/vmtr.sock /dev/nbd0 -b 4096
#   mount /dev/nbd0 /newroot
#   exec switch_root /newroot /sbin/init
#
# You can import any ARM64 Alpine/Ubuntu cloud raw rootfs image into a .vmtr file:
#   vm-tr import rootfs.raw dev.vmtr
#   vm-tr run dev.vmtr --kernel vmlinuz --initrd initrd.img
echo "See comments in scripts/make-guest.sh for building the vsock-NBD initramfs."
