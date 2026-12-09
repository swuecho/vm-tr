import Foundation
import Virtualization
import CVMtr

struct PortForward {
    let hostPort: UInt16
    let guestPort: UInt32
}

struct DirectoryMount {
    let hostPath: String
    let guestPath: String
    let readOnly: Bool
    let tag: String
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
    let mounts: [DirectoryMount]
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
    private var stopping = false
    private var signalSources: [DispatchSourceSignal] = []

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
        var fullCmdline = cfg.cmdline
        var fsDevices: [VZDirectorySharingDeviceConfiguration] = []
        for m in cfg.mounts {
            let share = VZSingleDirectoryShare(
                directory: VZSharedDirectory(url: URL(fileURLWithPath: m.hostPath), readOnly: m.readOnly)
            )
            let fsDev = VZVirtioFileSystemDeviceConfiguration(tag: m.tag)
            fsDev.share = share
            fsDevices.append(fsDev)
            fullCmdline += " vmtr.mount=\(m.tag):\(m.guestPath)"
        }
        boot.commandLine = fullCmdline
        config.bootLoader = boot
        if !fsDevices.isEmpty {
            config.directorySharingDevices = fsDevices
        }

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
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleControlClient(cfd)
                }
            }
        }
    }

    private func readExactFD(_ fd: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let r = read(fd, buf.advanced(by: off), count - off)
            if r < 0 {
                if errno == EINTR { continue }
                return false
            }
            if r == 0 { return false }
            off += r
        }
        return true
    }

    private func writeExactFD(_ fd: Int32, _ buf: UnsafePointer<UInt8>, _ count: Int) -> Bool {
        var off = 0
        while off < count {
            let w = write(fd, buf.advanced(by: off), count - off)
            if w < 0 {
                if errno == EINTR { continue }
                return false
            }
            if w == 0 { return false }
            off += w
        }
        return true
    }

    private func handleExecClient(_ cfd: Int32, command: String) {
        let cmdBytes = Array(command.utf8)
        guard cmdBytes.count > 0 && cmdBytes.count <= 65535 else {
            var endFrame: [UInt8] = [0x00, 1, 0x00]
            _ = writeExactFD(cfd, &endFrame, 3)
            close(cfd)
            return
        }
        vmQueue.async {
            guard let sockDev = self.vm.socketDevices.first as? VZVirtioSocketDevice else {
                var endFrame: [UInt8] = [0x00, 127, 0x00]
                _ = self.writeExactFD(cfd, &endFrame, 3)
                close(cfd)
                return
            }
            sockDev.connect(toPort: 10810) { result in
                switch result {
                case .failure:
                    var endFrame: [UInt8] = [0x00, 127, 0x00]
                    _ = self.writeExactFD(cfd, &endFrame, 3)
                    close(cfd)
                case .success(let conn):
                    let vfd = dup(conn.fileDescriptor)
                    guard vfd >= 0 else {
                        var endFrame: [UInt8] = [0x00, 127, 0x00]
                        _ = self.writeExactFD(cfd, &endFrame, 3)
                        close(cfd)
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            withExtendedLifetime(conn) {
                                close(vfd)
                                close(cfd)
                            }
                        }
                        var hdr: [UInt8] = [
                            0x04, 0x00,
                            UInt8((cmdBytes.count >> 8) & 0xff),
                            UInt8(cmdBytes.count & 0xff)
                        ]
                        var ack: UInt8 = 1
                        guard self.writeExactFD(vfd, &hdr, 4),
                              cmdBytes.withUnsafeBufferPointer({ self.writeExactFD(vfd, $0.baseAddress!, cmdBytes.count) }),
                              self.readExactFD(vfd, &ack, 1),
                              ack == 0 else {
                            var endFrame: [UInt8] = [0x00, 127, 0x00]
                            _ = self.writeExactFD(cfd, &endFrame, 3)
                            return
                        }
                        var fhdr = [UInt8](repeating: 0, count: 3)
                        var payload = [UInt8](repeating: 0, count: 65536)
                        while self.readExactFD(vfd, &fhdr, 3) {
                            if fhdr[0] == 0x01 {
                                let len = (Int(fhdr[1]) << 8) | Int(fhdr[2])
                                guard len <= payload.count, self.readExactFD(vfd, &payload, len) else { break }
                                if !self.writeExactFD(cfd, &fhdr, 3) || !self.writeExactFD(cfd, &payload, len) {
                                    break
                                }
                            } else if fhdr[0] == 0x00 {
                                _ = self.writeExactFD(cfd, &fhdr, 3)
                                break
                            } else {
                                break
                            }
                        }
                    }
                }
            }
        }
    }

    private func handleFilePut(_ cfd: Int32, guestPath: String, hostPath: String) {
        let gpBytes = Array(guestPath.utf8)
        guard gpBytes.count > 0 && gpBytes.count <= 65535 else {
            let msg = "ERR invalid guest path\n"
            _ = msg.withCString { write(cfd, $0, strlen($0)) }
            close(cfd)
            return
        }
        var st = stat()
        guard stat(hostPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            let msg = "ERR cannot read host file: \(hostPath)\n"
            _ = msg.withCString { write(cfd, $0, strlen($0)) }
            close(cfd)
            return
        }
        let fileSize = UInt64(st.st_size)
        let hfd = open(hostPath, O_RDONLY)
        guard hfd >= 0 else {
            let msg = "ERR open \(hostPath): \(String(cString: strerror(errno)))\n"
            _ = msg.withCString { write(cfd, $0, strlen($0)) }
            close(cfd)
            return
        }
        vmQueue.async {
            guard let sockDev = self.vm.socketDevices.first as? VZVirtioSocketDevice else {
                close(hfd)
                let msg = "ERR vsock unavailable\n"
                _ = msg.withCString { write(cfd, $0, strlen($0)) }
                close(cfd)
                return
            }
            sockDev.connect(toPort: 10810) { result in
                switch result {
                case .failure(let err):
                    close(hfd)
                    let msg = "ERR agent connect: \(err.localizedDescription)\n"
                    _ = msg.withCString { write(cfd, $0, strlen($0)) }
                    close(cfd)
                case .success(let conn):
                    let vfd = dup(conn.fileDescriptor)
                    guard vfd >= 0 else { close(hfd); close(cfd); return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            withExtendedLifetime(conn) {
                                close(hfd)
                                close(vfd)
                                close(cfd)
                            }
                        }
                        var hdr: [UInt8] = [
                            0x05, 0x00,
                            UInt8((gpBytes.count >> 8) & 0xff),
                            UInt8(gpBytes.count & 0xff)
                        ]
                        var szBuf = [UInt8](repeating: 0, count: 8)
                        var v = fileSize
                        for idx in stride(from: 7, through: 0, by: -1) {
                            szBuf[idx] = UInt8(v & 0xff)
                            v >>= 8
                        }
                        var ok = self.writeExactFD(vfd, &hdr, 4) &&
                                 gpBytes.withUnsafeBufferPointer({ self.writeExactFD(vfd, $0.baseAddress!, gpBytes.count) }) &&
                                 self.writeExactFD(vfd, &szBuf, 8)
                        var buf = [UInt8](repeating: 0, count: 32768)
                        while ok {
                            let r = read(hfd, &buf, buf.count)
                            if r == 0 { break }
                            if r < 0 {
                                if errno == EINTR { continue }
                                ok = false; break
                            }
                            if !self.writeExactFD(vfd, &buf, r) { ok = false; break }
                        }
                        var ack: UInt8 = 1
                        let reply = (ok && self.readExactFD(vfd, &ack, 1) && ack == 0)
                            ? "OK copied \(fileSize) bytes\n"
                            : "ERR failed writing guest file \(guestPath)\n"
                        _ = reply.withCString { write(cfd, $0, strlen($0)) }
                    }
                }
            }
        }
    }

    private func handleFileGet(_ cfd: Int32, guestPath: String, hostPath: String) {
        let gpBytes = Array(guestPath.utf8)
        guard gpBytes.count > 0 && gpBytes.count <= 65535 else {
            let msg = "ERR invalid guest path\n"
            _ = msg.withCString { write(cfd, $0, strlen($0)) }
            close(cfd)
            return
        }
        vmQueue.async {
            guard let sockDev = self.vm.socketDevices.first as? VZVirtioSocketDevice else {
                let msg = "ERR vsock unavailable\n"
                _ = msg.withCString { write(cfd, $0, strlen($0)) }
                close(cfd)
                return
            }
            sockDev.connect(toPort: 10810) { result in
                switch result {
                case .failure(let err):
                    let msg = "ERR agent connect: \(err.localizedDescription)\n"
                    _ = msg.withCString { write(cfd, $0, strlen($0)) }
                    close(cfd)
                case .success(let conn):
                    let vfd = dup(conn.fileDescriptor)
                    guard vfd >= 0 else { close(cfd); return }
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer {
                            withExtendedLifetime(conn) {
                                close(vfd)
                                close(cfd)
                            }
                        }
                        var hdr: [UInt8] = [
                            0x06, 0x00,
                            UInt8((gpBytes.count >> 8) & 0xff),
                            UInt8(gpBytes.count & 0xff)
                        ]
                        var ack: UInt8 = 1
                        guard self.writeExactFD(vfd, &hdr, 4),
                              gpBytes.withUnsafeBufferPointer({ self.writeExactFD(vfd, $0.baseAddress!, gpBytes.count) }),
                              self.readExactFD(vfd, &ack, 1),
                              ack == 0 else {
                            let msg = "ERR guest file not found: \(guestPath)\n"
                            _ = msg.withCString { write(cfd, $0, strlen($0)) }
                            return
                        }
                        var szBuf = [UInt8](repeating: 0, count: 8)
                        guard self.readExactFD(vfd, &szBuf, 8) else {
                            let msg = "ERR truncated response\n"
                            _ = msg.withCString { write(cfd, $0, strlen($0)) }
                            return
                        }
                        var fileSize: UInt64 = 0
                        for b in szBuf { fileSize = (fileSize << 8) | UInt64(b) }
                        let hfd = open(hostPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                        guard hfd >= 0 else {
                            let msg = "ERR open \(hostPath): \(String(cString: strerror(errno)))\n"
                            _ = msg.withCString { write(cfd, $0, strlen($0)) }
                            return
                        }
                        var buf = [UInt8](repeating: 0, count: 32768)
                        var rem = fileSize
                        var ok = true
                        while rem > 0 {
                            let chunk = Int(min(rem, UInt64(buf.count)))
                            if !self.readExactFD(vfd, &buf, chunk) || !self.writeExactFD(hfd, &buf, chunk) {
                                ok = false; break
                            }
                            rem -= UInt64(chunk)
                        }
                        close(hfd)
                        let reply = ok ? "OK copied \(fileSize) bytes\n" : "ERR failed writing host file \(hostPath)\n"
                        _ = reply.withCString { write(cfd, $0, strlen($0)) }
                    }
                }
            }
        }
    }

    private func initiateGracefulStop() {
        vmQueue.async {
            guard !self.stopping else { return }
            self.stopping = true
            // 1. Ask in-guest vmtr-agent for clean SIGTERM -> drain -> sync -> poweroff.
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
    }

    private func installSignalHandlers() {
        var sigs: [Int32] = [SIGTERM]
        if cfg.headless { sigs.append(SIGINT) }
        for sig in sigs {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: vmQueue)
            src.setEventHandler { [weak self] in
                self?.initiateGracefulStop()
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private func handleControlClient(_ cfd: Int32) {
        var data = Data()
        var tmp = [UInt8](repeating: 0, count: 4096)
        while data.count < 65536 {
            let n = read(cfd, &tmp, tmp.count)
            if n <= 0 { break }
            data.append(tmp, count: n)
            if tmp[0..<n].contains(0x0a) { break }
        }
        guard !data.isEmpty,
              let rawLine = String(data: data, encoding: .utf8) else {
            close(cfd)
            return
        }
        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("EXEC ") {
            let cmdStr = String(line.dropFirst(5))
            handleExecClient(cfd, command: cmdStr)
            return
        }
        if line.hasPrefix("PUT ") {
            let rest = String(line.dropFirst(4))
            let pair = rest.split(separator: "\t", maxSplits: 1).map(String.init)
            if pair.count == 2 {
                handleFilePut(cfd, guestPath: pair[0], hostPath: pair[1])
                return
            }
        }
        if line.hasPrefix("GET ") {
            let rest = String(line.dropFirst(4))
            let pair = rest.split(separator: "\t", maxSplits: 1).map(String.init)
            if pair.count == 2 {
                handleFileGet(cfd, guestPath: pair[0], hostPath: pair[1])
                return
            }
        }
        defer { close(cfd) }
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
            initiateGracefulStop()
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
        installSignalHandlers()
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
