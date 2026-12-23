import Foundation

public let vmtrVersion = "0.5.0"

public func die(_ msg: String) -> Never {
    fflush(stdout) // the error comes last, also where both go to one pipe
    fputs("vm-tr: \(msg)\n", stderr)
    exit(1)
}

public func fmtBytes(_ b: UInt64) -> String {
    if b >= (1 << 30) { return String(format: "%.1f GB", Double(b) / Double(1 << 30)) }
    if b >= (1 << 20) { return String(format: "%.1f MB", Double(b) / Double(1 << 20)) }
    if b >= (1 << 10) { return String(format: "%.1f KB", Double(b) / Double(1 << 10)) }
    return "\(b) B"
}

/// Resolves bundled guest assets (vmlinuz, initrd.img, alpine.vmtr) from:
/// 1. Explicit environment variable (VM_TR_KERNEL / VM_TR_INITRD / VM_TR_ALPINE)
/// 2. <executable>/../share/vm-tr/<name> (Homebrew & release tarball layout)
/// 3. <executable>/share/vm-tr/<name>
/// 4. <executable>/../Resources/share/vm-tr/<name> (vm-tr.app)
/// 5. ~/.vm-tr/<name>, then ~/.local/share/vm-tr/<name> (install.sh)
/// 6. ./guest/<name> (repo dev layout)
public func resolveAsset(_ name: String, envVar: String?) -> String? {
    let fm = FileManager.default
    if let env = envVar, let val = ProcessInfo.processInfo.environment[env], !val.isEmpty {
        if fm.fileExists(atPath: val) { return val }
    }
    var candidates: [String] = []
    if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() {
        candidates.append(exe.appendingPathComponent("../share/vm-tr/\(name)").standardized.path)
        candidates.append(exe.appendingPathComponent("share/vm-tr/\(name)").standardized.path)
        candidates.append(exe.appendingPathComponent("../Resources/share/vm-tr/\(name)").standardized.path) // vm-tr.app
    }
    candidates.append(fm.homeDirectoryForCurrentUser.appendingPathComponent(".vm-tr/\(name)").path)
    candidates.append(fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/vm-tr/\(name)").path) // install.sh
    candidates.append("guest/\(name)")
    for c in candidates {
        if fm.fileExists(atPath: c) { return c }
    }
    return nil
}

public func parseSize(_ s: String) -> UInt64 {
    let lower = s.lowercased()
    var mult: UInt64 = 1
    var numStr = lower
    if lower.hasSuffix("g") || lower.hasSuffix("gb") {
        mult = 1024 * 1024 * 1024
        numStr = lower.replacingOccurrences(of: "gb", with: "").replacingOccurrences(of: "g", with: "")
    } else if lower.hasSuffix("m") || lower.hasSuffix("mb") {
        mult = 1024 * 1024
        numStr = lower.replacingOccurrences(of: "mb", with: "").replacingOccurrences(of: "m", with: "")
    } else if lower.hasSuffix("k") || lower.hasSuffix("kb") {
        mult = 1024
        numStr = lower.replacingOccurrences(of: "kb", with: "").replacingOccurrences(of: "k", with: "")
    }
    guard let v = UInt64(numStr), v > 0 else {
        die("invalid size '\(s)' (examples: 512M, 4G)")
    }
    return v * mult
}

public func connectControl(_ vmtrPath: String) -> Int32? {
    let ctlPath = vmtrPath + ".ctl"
    guard FileManager.default.fileExists(atPath: ctlPath) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = ctlPath.utf8CString
    withUnsafeMutablePointer(to: &addr.sun_path.0) { ptr in
        _ = pathBytes.withUnsafeBufferPointer { buf in
            memcpy(ptr, buf.baseAddress, min(buf.count, 104))
        }
    }
    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        close(fd)
        return nil
    }
    return fd
}

func readExactClient(_ fd: Int32, _ buf: UnsafeMutablePointer<UInt8>, _ count: Int) -> Bool {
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

public func sendControl(_ vmtrPath: String, command: String) -> String? {
    guard let fd = connectControl(vmtrPath) else { return nil }
    defer { close(fd) }

    let msg = command + "\n"
    _ = msg.withCString { write(fd, $0, strlen($0)) }
    var buf = [UInt8](repeating: 0, count: 512)
    let n = read(fd, &buf, buf.count)
    guard n > 0 else { return nil }
    return String(bytes: buf[0..<n], encoding: .utf8)
}

/// Runs a shell command inside a running VM over vsock (via `<file>.ctl`).
/// If `streamToStdout` is true, writes chunks directly to stdout; otherwise captures into Data.
/// Returns `(exitCode, capturedOutput)` or `nil` if the VM control socket is unavailable.
/// `timeout` (seconds without output, 0: none) and `limit` (captured bytes) end the wait with code 127.
public func execControl(_ vmtrPath: String, command: String, streamToStdout: Bool,
                 timeout: Int = 0, limit: Int = .max) -> (Int32, Data)? {
    guard let fd = connectControl(vmtrPath) else { return nil }
    defer { close(fd) }
    if timeout > 0 {
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    let req = Array("EXEC \(command)\n".utf8)
    var off = 0
    while off < req.count {
        let w = req.withUnsafeBytes { ptr in
            write(fd, ptr.baseAddress!.advanced(by: off), req.count - off)
        }
        if w <= 0 { return nil }
        off += w
    }

    var captured = Data()
    var fhdr = [UInt8](repeating: 0, count: 3)
    var payload = [UInt8](repeating: 0, count: 65536)
    var exitCode: Int32 = 127

    while readExactClient(fd, &fhdr, 3) {
        if fhdr[0] == 0x01 {
            let len = (Int(fhdr[1]) << 8) | Int(fhdr[2])
            guard len <= payload.count, readExactClient(fd, &payload, len) else { break }
            if streamToStdout {
                var woff = 0
                while woff < len {
                    let w = payload.withUnsafeBytes { ptr in
                        write(STDOUT_FILENO, ptr.baseAddress!.advanced(by: woff), len - woff)
                    }
                    if w <= 0 { break }
                    woff += w
                }
            } else {
                captured.append(payload, count: len)
                if captured.count > limit { break }
            }
        } else if fhdr[0] == 0x00 {
            exitCode = Int32(fhdr[1])
            break
        } else {
            break
        }
    }
    return (exitCode, captured)
}
