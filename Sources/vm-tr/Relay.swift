import Foundation
import VmtrHost
import Virtualization

/// 10.0.2.2 in the guest is this Mac's 127.0.0.1 (`--host-loopback`): the in-guest agent takes the guest's
/// connections and passes each one here on vsock port 10811, with the port it asked for.
final class HostLoopback: NSObject, VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()

    func listen(on device: VZVirtioSocketDevice) {
        listener.delegate = self
        device.setSocketListener(listener, forPort: 10811)
    }

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        Thread.detachNewThread {
            let vfd = connection.fileDescriptor
            var hdr = [UInt8](repeating: 0, count: 4)
            if recv(vfd, &hdr, 4, MSG_WAITALL) == 4, hdr[0] == 0x07 {
                let tcp = dialLoopback(UInt16(hdr[2]) << 8 | UInt16(hdr[3]))
                var status: UInt8 = tcp >= 0 ? 0x00 : 0x01
                if write(vfd, &status, 1) == 1, tcp >= 0 { relayFramed(tcp: tcp, vsock: vfd) }
                if tcp >= 0 { close(tcp) }
            }
            connection.close()
        }
        return true
    }
}

private func dialLoopback(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return -1 }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard rc == 0 else {
        close(fd)
        return -1
    }
    var one: Int32 = 1
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    return fd
}

/// Closes with a reset, so a client sees a refused connection rather than an empty one.
func resetTCP(_ fd: Int32) {
    var now = linger(l_onoff: 1, l_linger: 0)
    setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, socklen_t(MemoryLayout<linger>.size))
    close(fd)
}

/// Relays until both directions have ended. On vsock every chunk is preceded by its length (4 bytes,
/// big-endian) and length 0 ends a direction, rather than a vsock half-close (see relay_framed in
/// scripts/vmtr_agent.c). An error ends both directions.
func relayFramed(tcp: Int32, vsock: Int32) {
    let sent = DispatchSemaphore(value: 0)
    let abort = {
        shutdown(tcp, SHUT_RDWR)
        shutdown(vsock, SHUT_RDWR)
    }
    Thread.detachNewThread {
        if !sendFramed(tcp, vsock) { _ = abort() }
        sent.signal()
    }
    if !receiveFramed(vsock, tcp) { _ = abort() }
    sent.wait()
}

private let frameMax = 65536

private func writeAll(_ fd: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Bool {
    var off = 0
    while off < count {
        let n = write(fd, bytes + off, count - off)
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { return false }
        off += n
    }
    return true
}

private func sendFramed(_ tcp: Int32, _ vsock: Int32) -> Bool {
    let buf = UnsafeMutableRawPointer.allocate(byteCount: frameMax + 4, alignment: 16)
    defer { buf.deallocate() }
    while true {
        let n = read(tcp, buf + 4, frameMax)
        if n < 0 && errno == EINTR { continue }
        if n < 0 { return false }
        buf.storeBytes(of: UInt32(n).bigEndian, as: UInt32.self)
        if !writeAll(vsock, buf, n + 4) { return false }
        if n == 0 { return true }
    }
}

private func receiveFramed(_ vsock: Int32, _ tcp: Int32) -> Bool {
    let buf = UnsafeMutableRawPointer.allocate(byteCount: frameMax, alignment: 16)
    defer { buf.deallocate() }
    while true {
        guard recv(vsock, buf, 4, MSG_WAITALL) == 4 else { return false }
        let count = Int(UInt32(bigEndian: buf.load(as: UInt32.self)))
        if count == 0 {
            shutdown(tcp, SHUT_WR)
            return true
        }
        guard count <= frameMax, recv(vsock, buf, count, MSG_WAITALL) == count, writeAll(tcp, buf, count) else { return false }
    }
}

/// The VM runs in a helper process of the system's, which can outlive a killed vm-tr for a moment. Two VMs
/// writing one raw image would ruin it, so wait until the last one has let go of it.
func waitUntilReleased(_ path: String) {
    let deadline = Date().addingTimeInterval(10)
    while true {
        var pids = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpidspath(UInt32(PROC_ALL_PIDS), 0, path, 0, &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        let held = bytes > 0 && pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size).contains { pid in
            var name = [CChar](repeating: 0, count: 1024)
            return pid != 0 && proc_pidpath(pid, &name, 1024) > 0 && String(cString: name).contains("com.apple.Virtualization.VirtualMachine")
        }
        if !held { return }
        if Date() > deadline { die("another VM still has \(path) open") }
        usleep(50_000)
    }
}
