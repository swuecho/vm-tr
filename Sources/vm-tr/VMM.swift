import Foundation
import Virtualization
import CVMtr

struct PortForward {
    let hostPort: UInt16
    let guestPort: UInt32
}

struct VMRunConfig {
    let vmtrPath: String
    let kernelPath: String
    let initrdPath: String?
    let cmdline: String
    let cpus: Int
    let memoryMB: UInt64
    let nbdPort: UInt32
    let restoreState: Bool
    let headless: Bool
    let portForwards: [PortForward]
}

/// Bridges incoming vsock connections on `nbdPort` to `vmtr_nbd_serve`.
final class NBDVsockDelegate: NSObject, VZVirtioSocketListenerDelegate {
    private let store: OpaquePointer
    private let queue = DispatchQueue(label: "vmtr.nbd.connections", attributes: .concurrent)

    init(store: OpaquePointer) {
        self.store = store
    }

    func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        let dupFD = dup(connection.fileDescriptor)
        guard dupFD >= 0 else { return false }
        let storeRef = self.store
        // Keep connection alive until NBD session finishes.
        queue.async {
            withExtendedLifetime(connection) {
                _ = vmtr_nbd_serve(storeRef, dupFD)
                close(dupFD)
            }
        }
        return true
    }
}

/// Manages a running Linux VM backed by a single .vmtr CoW file over vsock/NBD,
/// plus a local Unix control socket (`<file>.ctl`) for live `MARK` / `STOP`.
final class VTRunner: NSObject, VZVirtualMachineDelegate {
    private let cfg: VMRunConfig
    private let store: OpaquePointer
    private let vmQueue = DispatchQueue(label: "vmtr.vz.queue")
    private var vm: VZVirtualMachine!
    private var nbdDelegate: NBDVsockDelegate!
    private var nbdListener: VZVirtioSocketListener!
    private var ctlFD: Int32 = -1
    private var ctlPath: String
    private var fwdFDs: [Int32] = []
    private var origTermios = termios()
    private var rawModeEnabled = false
    private var cleanedUp = false

    init(cfg: VMRunConfig) throws {
        self.cfg = cfg
        self.ctlPath = cfg.vmtrPath + ".ctl"
        var errBuf = [CChar](repeating: 0, count: 256)
        guard let s = vmtr_open(cfg.vmtrPath, 0, &errBuf, errBuf.count) else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(cString: errBuf)
            ])
        }
        self.store = s
        super.init()
    }

    private func cleanup() {
        guard !cleanedUp else { return }
        cleanedUp = true
        restoreTerminal()
        for f in fwdFDs { close(f) }
        fwdFDs.removeAll()
        if ctlFD >= 0 {
            close(ctlFD)
            ctlFD = -1
        }
        unlink(ctlPath)
        vmtr_close(store)
    }

    deinit {
        cleanup()
    }

    private func enableRawTerminal() {
        guard isatty(STDIN_FILENO) != 0 else { return }
        if tcgetattr(STDIN_FILENO, &origTermios) == 0 {
            var raw = origTermios
            cfmakeraw(&raw)
            raw.c_oflag |= tcflag_t(OPOST)
            if tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 {
                rawModeEnabled = true
            }
        }
    }

    private func restoreTerminal() {
        if rawModeEnabled {
            tcsetattr(STDIN_FILENO, TCSANOW, &origTermios)
            rawModeEnabled = false
        }
    }

    private func buildConfiguration() throws -> VZVirtualMachineConfiguration {
        let config = VZVirtualMachineConfiguration()
        config.cpuCount = max(VZVirtualMachineConfiguration.minimumAllowedCPUCount,
                              min(cfg.cpus, VZVirtualMachineConfiguration.maximumAllowedCPUCount))
        config.memorySize = cfg.memoryMB * 1024 * 1024

        let boot = VZLinuxBootLoader(kernelURL: URL(fileURLWithPath: cfg.kernelPath))
        if let initrd = cfg.initrdPath {
            boot.initialRamdiskURL = URL(fileURLWithPath: initrd)
        }
        boot.commandLine = cfg.cmdline
        config.bootLoader = boot

        let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
        if cfg.headless {
            let nullRead = FileHandle(forReadingAtPath: "/dev/null")!
            let nullWrite = FileHandle(forWritingAtPath: "/dev/null")!
            serial.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: nullRead,
                fileHandleForWriting: nullWrite
            )
        } else {
            serial.attachment = VZFileHandleSerialPortAttachment(
                fileHandleForReading: FileHandle.standardInput,
                fileHandleForWriting: FileHandle.standardOutput
            )
        }
        config.serialPorts = [serial]

        let net = VZVirtioNetworkDeviceConfiguration()
        net.attachment = VZNATNetworkDeviceAttachment()
        config.networkDevices = [net]

        config.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
        config.socketDevices = [VZVirtioSocketDeviceConfiguration()]

        try config.validate()
        return config
    }

    private func startControlSocket() {
        unlink(ctlPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = ctlPath.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
            _ = pathBytes.withUnsafeBufferPointer { buf in
                memcpy(ptr, buf.baseAddress, min(buf.count, 104))
            }
        }
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 8) == 0 else {
            close(fd)
            return
        }
        self.ctlFD = fd

        DispatchQueue.global(qos: .utility).async { [weak self] in
            while let self = self, self.ctlFD >= 0 {
                let cfd = accept(self.ctlFD, nil, nil)
                if cfd < 0 { break }
                self.handleControlClient(cfd)
                close(cfd)
            }
        }
    }

    private func handleControlClient(_ cfd: Int32) {
        var buf = [UInt8](repeating: 0, count: 512)
        let n = read(cfd, &buf, buf.count - 1)
        guard n > 0 else { return }
        let line = String(bytes: buf[0..<n], encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
        guard let cmd = parts.first else { return }

        if cmd == "PING" {
            let reply = "OK pid=\(getpid())\n"
            _ = reply.withCString { write(cfd, $0, strlen($0)) }
        } else if cmd == "MARK" {
            let name = parts.count > 1 ? parts[1] : ""
            let withRam = parts.count > 2 && parts[2] == "--with-ram"
            let reply = self.performLiveSnapshot(mark: name, withRam: withRam)
            _ = reply.withCString { write(cfd, $0, strlen($0)) }
        } else if cmd == "STOP" {
            let reply = "OK stopping\n"
            _ = reply.withCString { write(cfd, $0, strlen($0)) }
            vmQueue.async {
                // 1. Ask in-guest vmtr-agent for clean SIGTERM -> sync -> poweroff.
                if let sockDev = self.vm.socketDevices.first as? VZVirtioSocketDevice {
                    sockDev.connect(toPort: 10810) { res in
                        if case .success(let conn) = res {
                            var hdr: [UInt8] = [0x02, 0x00, 0x00, 0x00]
                            _ = write(conn.fileDescriptor, &hdr, 4)
                            var ack: UInt8 = 0
                            _ = read(conn.fileDescriptor, &ack, 1)
                            conn.close()
                        }
                    }
                }
                _ = try? self.vm.requestStop()
                // 2. Fallback if guest has no agent / is hung: pause, commit root, stop.
                self.vmQueue.asyncAfter(deadline: .now() + 3.0) {
                    self.vm.pause { _ in
                        var gen: UInt64 = 0
                        var errBuf = [CChar](repeating: 0, count: 256)
                        if vmtr_commit(self.store, "", nil, 0, &gen, &errBuf, errBuf.count) == 0 {
                            fputs("vm-tr: committed root \(gen) on stop\n", stderr)
                        }
                        self.vm.stop { _ in
                            self.cleanup()
                            exit(0)
                        }
                    }
                }
            }
        } else {
            let reply = "ERR unknown command\n"
            _ = reply.withCString { write(cfd, $0, strlen($0)) }
        }
    }

    /// Pauses the VM, flushes disk, optionally saves VM RAM state, commits an
    /// immutable CoW root in .vmtr, and resumes the VM.
    private func performLiveSnapshot(mark: String, withRam: Bool) -> String {
        let sem = DispatchSemaphore(value: 0)
        var result = "ERR snapshot failed\n"

        vmQueue.async {
            self.vm.pause { pauseRes in
                if case .failure(let pauseErr) = pauseRes {
                    result = "ERR pause: \(pauseErr.localizedDescription)\n"
                    sem.signal()
                    return
                }

                let finishCommit: (Data?) -> Void = { stateData in
                    var gen: UInt64 = 0
                    var errBuf = [CChar](repeating: 0, count: 256)
                    let rc: Int32
                    if let data = stateData {
                        rc = data.withUnsafeBytes { raw in
                            vmtr_commit(self.store, mark, raw.baseAddress, raw.count, &gen, &errBuf, errBuf.count)
                        }
                    } else {
                        rc = vmtr_commit(self.store, mark, nil, 0, &gen, &errBuf, errBuf.count)
                    }
                    if rc == 0 {
                        result = "OK root \(gen)\n"
                    } else {
                        result = "ERR commit: \(String(cString: errBuf))\n"
                    }
                    self.vm.resume { _ in
                        sem.signal()
                    }
                }

                if withRam {
                    let tmpURL = URL(fileURLWithPath: "/tmp/vmtr-state-\(getpid()).vzsave")
                    try? FileManager.default.removeItem(at: tmpURL)
                    self.vm.saveMachineStateTo(url: tmpURL) { saveErr in
                        if let saveErr = saveErr {
                            result = "ERR saveMachineStateTo: \(saveErr.localizedDescription)\n"
                            self.vm.resume { _ in sem.signal() }
                            return
                        }
                        let data = try? Data(contentsOf: tmpURL)
                        try? FileManager.default.removeItem(at: tmpURL)
                        finishCommit(data)
                    }
                } else {
                    finishCommit(nil)
                }
            }
        }
        sem.wait()
        return result
    }

    private func startPortForwards() {
        for pf in cfg.portForwards {
            let lfd = socket(AF_INET, SOCK_STREAM, 0)
            guard lfd >= 0 else { continue }
            var one: Int32 = 1
            setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = pf.hostPort.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0, Darwin.listen(lfd, 64) == 0 else {
                fputs("vm-tr: warning: could not bind 127.0.0.1:\(pf.hostPort)\n", stderr)
                close(lfd)
                continue
            }
            fwdFDs.append(lfd)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                while let self = self {
                    let cfd = accept(lfd, nil, nil)
                    if cfd < 0 { break }
                    self.bridgeTCPToVsock(tcpFD: cfd, guestPort: pf.guestPort)
                }
            }
        }
    }

    private func bridgeTCPToVsock(tcpFD: Int32, guestPort: UInt32) {
        var one: Int32 = 1
        setsockopt(tcpFD, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        vmQueue.async {
            guard let sockDev = self.vm.socketDevices.first as? VZVirtioSocketDevice else {
                close(tcpFD)
                return
            }
            // Connect to the built-in initrd vmtr-agent on vsock port 10810.
            sockDev.connect(toPort: 10810) { result in
                switch result {
                case .failure:
                    close(tcpFD)
                case .success(let conn):
                    let vfd = dup(conn.fileDescriptor)
                    guard vfd >= 0 else { close(tcpFD); return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        // Send 4-byte CMD_TCP_CONNECT header [0x01, 0x00, port_hi, port_lo]
                        var hdr: [UInt8] = [
                            0x01, 0x00,
                            UInt8((guestPort >> 8) & 0xff),
                            UInt8(guestPort & 0xff)
                        ]
                        var ack: UInt8 = 1
                        guard write(vfd, &hdr, 4) == 4,
                              read(vfd, &ack, 1) == 1,
                              ack == 0 else {
                            withExtendedLifetime(conn) {
                                close(tcpFD)
                                close(vfd)
                            }
                            return
                        }
                        let pump: (Int32, Int32, DispatchGroup) -> Void = { src, dst, grp in
                            DispatchQueue.global(qos: .userInitiated).async {
                                var buf = [UInt8](repeating: 0, count: 65536)
                                while true {
                                    let n = read(src, &buf, buf.count)
                                    if n <= 0 { break }
                                    var off = 0
                                    while off < n {
                                        let w = buf.withUnsafeBytes { ptr in
                                            write(dst, ptr.baseAddress!.advanced(by: off), n - off)
                                        }
                                        if w <= 0 { off = n; break }
                                        off += w
                                    }
                                }
                                shutdown(dst, SHUT_WR)
                                grp.leave()
                            }
                        }
                        let grp = DispatchGroup()
                        grp.enter(); grp.enter()
                        pump(tcpFD, vfd, grp)
                        pump(vfd, tcpFD, grp)
                        grp.notify(queue: DispatchQueue.global(qos: .utility)) {
                            withExtendedLifetime(conn) {
                                close(tcpFD)
                                close(vfd)
                            }
                        }
                    }
                }
            }
        }
    }

    func run() throws {
        let config = try buildConfiguration()
        self.vm = VZVirtualMachine(configuration: config, queue: vmQueue)
        self.vm.delegate = self

        self.nbdDelegate = NBDVsockDelegate(store: store)
        self.nbdListener = VZVirtioSocketListener()
        self.nbdListener.delegate = self.nbdDelegate

        startControlSocket()
        startPortForwards()
        if !cfg.headless {
            enableRawTerminal()
        }

        let doneSem = DispatchSemaphore(value: 0)
        var startError: Error?

        vmQueue.async {
            if let sockDev = self.vm.socketDevices.first as? VZVirtioSocketDevice {
                sockDev.setSocketListener(self.nbdListener, forPort: self.cfg.nbdPort)
            }

            if self.cfg.restoreState {
                var ptr: UnsafeMutablePointer<UInt8>?
                var len: Int = 0
                var errBuf = [CChar](repeating: 0, count: 256)
                if vmtr_read_head_state(self.store, &ptr, &len, &errBuf, errBuf.count) == 0,
                   let p = ptr, len > 0 {
                    let tmpURL = URL(fileURLWithPath: "/tmp/vmtr-restore-\(getpid()).vzsave")
                    let data = Data(bytesNoCopy: p, count: len, deallocator: .free)
                    try? data.write(to: tmpURL)
                    self.vm.restoreMachineStateFrom(url: tmpURL) { err in
                        try? FileManager.default.removeItem(at: tmpURL)
                        if let err = err {
                            startError = err
                            doneSem.signal()
                            return
                        }
                        self.vm.resume { rres in
                            if case .failure(let rerr) = rres {
                                startError = rerr
                                doneSem.signal()
                            }
                        }
                    }
                    return
                }
            }

            self.vm.start { result in
                if case .failure(let err) = result {
                    startError = err
                    doneSem.signal()
                }
            }
        }

        // Wait until VM stops or fails to start.
        if startError == nil {
            RunLoop.main.run()
        }
        if let err = startError {
            throw err
        }
    }

    func guestDidStop(_ virtualMachine: VZVirtualMachine) {
        restoreTerminal()
        var gen: UInt64 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        if vmtr_commit(store, "", nil, 0, &gen, &errBuf, errBuf.count) == 0 {
            fputs("\nvm-tr: guest stopped cleanly; committed root \(gen)\n", stderr)
        }
        cleanup()
        exit(0)
    }

    func virtualMachine(_ virtualMachine: VZVirtualMachine, didStopWithError error: Error) {
        restoreTerminal()
        fputs("\nvm-tr: VM stopped with error: \(error.localizedDescription)\n", stderr)
        cleanup()
        exit(1)
    }
}
