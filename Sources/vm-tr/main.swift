import Foundation
import CVMtr

let vmtrVersion = "0.4.0"

func die(_ msg: String) -> Never {
    fputs("vm-tr: \(msg)\n", stderr)
    exit(1)
}

func fmtBytes(_ b: UInt64) -> String {
    if b >= (1 << 30) { return String(format: "%.1f GB", Double(b) / Double(1 << 30)) }
    if b >= (1 << 20) { return String(format: "%.1f MB", Double(b) / Double(1 << 20)) }
    if b >= (1 << 10) { return String(format: "%.1f KB", Double(b) / Double(1 << 10)) }
    return "\(b) B"
}

/// Resolves bundled guest assets (vmlinuz, initrd.img, alpine.vmtr) from:
/// 1. Explicit environment variable (VM_TR_KERNEL / VM_TR_INITRD / VM_TR_ALPINE)
/// 2. <executable>/../share/vm-tr/<name> (Homebrew & release tarball layout)
/// 3. <executable>/share/vm-tr/<name>
/// 4. ~/.vm-tr/<name>
/// 5. ./guest/<name> (repo dev layout)
func resolveAsset(_ name: String, envVar: String?) -> String? {
    let fm = FileManager.default
    if let env = envVar, let val = ProcessInfo.processInfo.environment[env], !val.isEmpty {
        if fm.fileExists(atPath: val) { return val }
    }
    var candidates: [String] = []
    if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent() {
        candidates.append(exe.appendingPathComponent("../share/vm-tr/\(name)").standardized.path)
        candidates.append(exe.appendingPathComponent("share/vm-tr/\(name)").standardized.path)
    }
    candidates.append(fm.homeDirectoryForCurrentUser.appendingPathComponent(".vm-tr/\(name)").path)
    candidates.append("guest/\(name)")
    for c in candidates {
        if fm.fileExists(atPath: c) { return c }
    }
    return nil
}

func parseSize(_ s: String) -> UInt64 {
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

func connectControl(_ vmtrPath: String) -> Int32? {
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

func sendControl(_ vmtrPath: String, command: String) -> String? {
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
func execControl(_ vmtrPath: String, command: String, streamToStdout: Bool) -> (Int32, Data)? {
    guard let fd = connectControl(vmtrPath) else { return nil }
    defer { close(fd) }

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

func printUsage() -> Never {
    fputs("""
    usage: vm-tr init FILE [--size SIZE | --alpine]
           vm-tr pull IMAGE [OUT.vmtr] [--size SIZE] [--kernel VMLINUZ] [--initrd INITRD]
           vm-tr import RAW.img FILE
           vm-tr export FILE RAW.img [GEN|MARK]
           vm-tr run FILE [--kernel VMLINUZ] [--initrd INITRD] [--cpus N] [--memory MB] [--port HOST:GUEST]... [--mount HOST:GUEST[:ro]]... [--headless] [--cmdline STR] [--restore-state]
           vm-tr exec FILE [--] COMMAND...
           vm-tr cp SRC DST             (LOCAL VM.vmtr:GUEST_PATH or VM.vmtr:GUEST_PATH LOCAL)
           vm-tr status FILE
           vm-tr ps [DIR] [-a|--all]
           vm-tr mark FILE NAME [--with-ram]
           vm-tr stop FILE
           vm-tr roots FILE
           vm-tr set-head FILE GEN|MARK
           vm-tr branch SRC DST [GEN|MARK]
           vm-tr drop FILE GEN|MARK
           vm-tr gc FILE
           vm-tr fsck FILE
           vm-tr mcp
           vm-tr --version

    """, stderr)
    exit(1)
}

let args = CommandLine.arguments
if args.count >= 2 && (args[1] == "--version" || args[1] == "-V" || args[1] == "version") {
    print("vm-tr \(vmtrVersion)")
    exit(0)
}
if args.count >= 2 && args[1] == "mcp" {
    guard let selfExe = Bundle.main.executableURL?.path else {
        die("could not resolve vm-tr executable path")
    }
    VmtrMCP.run(selfExe: selfExe)
}
if args.count >= 2 && (args[1] == "ps" || args[1] == "list") {
    var dir = "."
    var showAll = false
    var i = 2
    while i < args.count {
        if args[i] == "-a" || args[i] == "--all" {
            showAll = true; i += 1
        } else if !args[i].hasPrefix("-") {
            dir = args[i]; i += 1
        } else {
            die("unknown option \(args[i])")
        }
    }
    let fm = FileManager.default
    guard let items = try? fm.contentsOfDirectory(atPath: dir) else {
        die("cannot list directory \(dir)")
    }
    let vmtrFiles = items.filter { $0.hasSuffix(".vmtr") }.sorted()
    var rows: [(String, String, String, String, String)] = []
    for name in vmtrFiles {
        let full = (dir == ".") ? name : (dir as NSString).appendingPathComponent(name)
        var pidStr = "-"
        var state = "stopped"
        if let reply = sendControl(full, command: "PING")?.trimmingCharacters(in: .whitespacesAndNewlines),
           reply.hasPrefix("OK") {
            state = "running"
            let detail = reply.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if detail.hasPrefix("pid=") {
                pidStr = String(detail.dropFirst(4))
            }
        }
        if !showAll && state != "running" { continue }

        var st = stat()
        let sizeStr: String
        if stat(full, &st) == 0 {
            sizeStr = fmtBytes(UInt64(st.st_blocks) * 512)
        } else {
            sizeStr = "?"
        }

        var headStr = "-"
        var entsPtr: UnsafeMutablePointer<VmtrRootEnt>?
        var nroots: UInt32 = 0
        var headBlk: UInt32 = 0
        var localErr = [CChar](repeating: 0, count: 256)
        if vmtr_list_roots(full, &entsPtr, &nroots, &headBlk, &localErr, localErr.count) == 0 {
            if let ents = entsPtr {
                for idx in 0..<Int(nroots) {
                    let e = ents[idx]
                    if e.blk == headBlk {
                        var nameCopy = e.name
                        let m = withUnsafePointer(to: &nameCopy) {
                            $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
                        }
                        headStr = m.isEmpty ? "r\(e.gen)" : "r\(e.gen)(\(m))"
                        break
                    }
                }
            }
            free(entsPtr)
        }
        rows.append((state, pidStr, headStr, sizeStr, full))
    }
    if rows.isEmpty {
        print(showAll ? "no .vmtr files in \(dir)" : "no running VMs in \(dir) (use -a to show stopped)")
    } else {
        print("STATE    PID     HEAD            DISK      FILE")
        for (st, pid, head, sz, path) in rows {
            let sCol = st.padding(toLength: 8, withPad: " ", startingAt: 0)
            let pCol = pid.padding(toLength: 7, withPad: " ", startingAt: 0)
            let hCol = head.padding(toLength: 15, withPad: " ", startingAt: 0)
            let dCol = sz.padding(toLength: 9, withPad: " ", startingAt: 0)
            print("\(sCol) \(pCol) \(hCol) \(dCol) \(path)")
        }
    }
    exit(0)
}
if args.count < 3 { printUsage() }

let cmd = args[1]
var errBuf = [CChar](repeating: 0, count: 256)

switch cmd {
case "init":
    let file = args[2]
    var sizeStr = "4G"
    var useAlpine = false
    var i = 3
    while i < args.count {
        if args[i] == "--size" && i + 1 < args.count {
            sizeStr = args[i + 1]; i += 2
        } else if args[i] == "--alpine" {
            useAlpine = true; i += 1
        } else {
            die("unknown option \(args[i])")
        }
    }
    if useAlpine {
        guard let base = resolveAsset("alpine.vmtr", envVar: "VM_TR_ALPINE") else {
            die("bundled alpine.vmtr not found (install release bundle, set VM_TR_ALPINE, or run ./scripts/make-guest.sh)")
        }
        var cow: Int32 = 0
        if vmtr_branch(base, file, nil, &cow, &errBuf, errBuf.count) != 0 {
            die(String(cString: errBuf))
        }
        print("initialized \(file) from alpine template (\(cow != 0 ? "copy-on-write" : "copied"))")
    } else {
        let bytes = parseSize(sizeStr)
        if vmtr_create(file, bytes, &errBuf, errBuf.count) != 0 {
            die(String(cString: errBuf))
        }
        print("initialized \(file) (\(sizeStr), sparse CoW root 1)")
    }

case "pull":
    let image = args[2]
    var outFile: String?
    var sizeStr = "2G"
    var kernelOpt: String?
    var initrdOpt: String?
    var i = 3
    while i < args.count {
        switch args[i] {
        case "--size":
            guard i + 1 < args.count else { die("--size needs a value (e.g. 2G)") }
            sizeStr = args[i + 1]; i += 2
        case "--kernel":
            guard i + 1 < args.count else { die("--kernel needs a path") }
            kernelOpt = args[i + 1]; i += 2
        case "--initrd":
            guard i + 1 < args.count else { die("--initrd needs a path") }
            initrdOpt = args[i + 1]; i += 2
        default:
            if !args[i].hasPrefix("-") && outFile == nil {
                outFile = args[i]; i += 1
            } else {
                die("unknown option \(args[i])")
            }
        }
    }
    guard let selfExe = Bundle.main.executableURL?.path else {
        die("could not resolve vm-tr executable path")
    }
    do {
        try VmtrOCI.pull(
            image: image,
            outFile: outFile,
            sizeStr: sizeStr,
            kernelOpt: kernelOpt,
            initrdOpt: initrdOpt,
            selfExe: selfExe
        )
    } catch {
        die(error.localizedDescription)
    }

case "status":
    let file = args[2]
    var st = stat()
    guard stat(file, &st) == 0 else {
        die("\(file): \(String(cString: strerror(errno)))")
    }
    var entsPtr: UnsafeMutablePointer<VmtrRootEnt>?
    var nroots: UInt32 = 0
    var headBlk: UInt32 = 0
    if vmtr_list_roots(file, &entsPtr, &nroots, &headBlk, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    defer { free(entsPtr) }

    var runningInfo = "stopped"
    if let reply = sendControl(file, command: "PING")?.trimmingCharacters(in: .whitespacesAndNewlines),
       reply.hasPrefix("OK") {
        let detail = reply.dropFirst(2).trimmingCharacters(in: .whitespaces)
        runningInfo = detail.isEmpty ? "running" : "running (\(detail))"
    }
    var headGen: UInt64 = 0
    var headPages: UInt64 = 0
    var headMark = ""
    if let ents = entsPtr {
        for idx in 0..<Int(nroots) {
            let e = ents[idx]
            if e.blk == headBlk {
                headGen = e.gen
                headPages = e.live_blocks
                var nameCopy = e.name
                headMark = withUnsafePointer(to: &nameCopy) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
                }
                break
            }
        }
    }
    let diskBytes = UInt64(st.st_blocks) * 512
    let apparentBytes = UInt64(st.st_size)
    let markSuffix = headMark.isEmpty ? "" : " (mark=\(headMark))"
    print("file:    \(file)")
    print("state:   \(runningInfo)")
    print("head:    root \(headGen)\(markSuffix), \(headPages) live pages (\(fmtBytes(headPages * 8192)))")
    print("roots:   \(nroots)")
    print("size:    \(fmtBytes(diskBytes)) on disk (\(fmtBytes(apparentBytes)) apparent)")

case "import":
    if args.count < 4 { die("usage: vm-tr import RAW.img FILE") }
    if vmtr_import_raw(args[2], args[3], &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("imported \(args[2]) -> \(args[3]) (mark: imported)")

case "export":
    if args.count < 4 { die("usage: vm-tr export FILE RAW.img [GEN|MARK]") }
    let target = args.count > 4 ? args[4] : nil
    if vmtr_export_raw(args[2], args[3], target, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("exported \(args[2]) -> \(args[3])")

case "roots":
    var entsPtr: UnsafeMutablePointer<VmtrRootEnt>?
    var nroots: UInt32 = 0
    var headBlk: UInt32 = 0
    if vmtr_list_roots(args[2], &entsPtr, &nroots, &headBlk, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    defer { free(entsPtr) }
    let fmt = ISO8601DateFormatter()
    print("gen    block  time                     pages  info")
    if let ents = entsPtr {
        for idx in 0..<Int(nroots) {
            let e = ents[idx]
            let date = Date(timeIntervalSince1970: Double(e.time_us) / 1_000_000.0)
            let tStr = fmt.string(from: date)
            var nameCopy = e.name
            let markName = withUnsafePointer(to: &nameCopy) {
                $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
            }
            var info: [String] = []
            if e.blk == headBlk { info.append("* head") }
            if (e.flags & VMTR_ROOT_HAS_STATE) != 0 { info.append("ram") }
            if !markName.isEmpty { info.append("mark=\(markName)") }
            let genCol = String(e.gen).padding(toLength: 6, withPad: " ", startingAt: 0)
            let blkCol = String(e.blk).padding(toLength: 6, withPad: " ", startingAt: 0)
            let timeCol = tStr.padding(toLength: 22, withPad: " ", startingAt: 0)
            let pgCol = String(e.live_blocks).padding(toLength: 8, withPad: " ", startingAt: 0)
            print("\(genCol) \(blkCol) \(timeCol) \(pgCol) \(info.joined(separator: " "))")
        }
    }

case "set-head":
    if args.count < 4 { die("usage: vm-tr set-head FILE GEN|MARK") }
    var gen: UInt64 = 0
    if vmtr_set_head(args[2], args[3], &gen, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("head is now root \(gen)")

case "branch":
    if args.count < 4 { die("usage: vm-tr branch SRC DST [GEN|MARK]") }
    let target = args.count > 4 ? args[4] : nil
    var cow: Int32 = 0
    if vmtr_branch(args[2], args[3], target, &cow, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("branched \(args[2]) -> \(args[3]) (\(cow != 0 ? "copy-on-write" : "copied"))")

case "drop":
    if args.count < 4 { die("usage: vm-tr drop FILE GEN|MARK") }
    if vmtr_drop(args[2], args[3], &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("dropped \(args[3]) and reclaimed space")

case "gc":
    var freed: UInt64 = 0
    if vmtr_gc(args[2], &freed, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("gc complete: freed \(freed) blocks (\(freed * 8) KB)")

case "fsck":
    var res = VmtrFsckResult()
    if vmtr_fsck(args[2], &res, &errBuf, errBuf.count) != 0 {
        die(String(cString: errBuf))
    }
    print("\(args[2]): \(res.nroots) roots, \(res.total_blocks) blocks (\(res.used_blocks) in use, \(res.free_blocks) free), \(res.problems) problems")
    if res.problems > 0 { exit(2) }

case "mark":
    if args.count < 4 { die("usage: vm-tr mark FILE NAME [--with-ram]") }
    let file = args[2]
    let name = args[3]
    let withRam = args.count > 4 && args[4] == "--with-ram"
    if let reply = sendControl(file, command: withRam ? "MARK \(name) --with-ram" : "MARK \(name)") {
        print(reply.trimmingCharacters(in: .whitespacesAndNewlines))
        if !reply.hasPrefix("OK") { exit(1) }
    } else {
        guard let s = vmtr_open(file, 0, &errBuf, errBuf.count) else {
            die(String(cString: errBuf))
        }
        var gen: UInt64 = 0
        if vmtr_commit(s, name, nil, 0, &gen, &errBuf, errBuf.count) != 0 {
            vmtr_close(s)
            die(String(cString: errBuf))
        }
        vmtr_close(s)
        print("marked root \(gen) as '\(name)'")
    }

case "stop":
    if let reply = sendControl(args[2], command: "STOP") {
        print(reply.trimmingCharacters(in: .whitespacesAndNewlines))
    } else {
        die("\(args[2]) is not running")
    }

case "exec":
    if args.count < 4 { die("usage: vm-tr exec FILE [--] COMMAND...") }
    let file = args[2]
    var cmdStart = 3
    if args[cmdStart] == "--" { cmdStart += 1 }
    if cmdStart >= args.count { die("usage: vm-tr exec FILE [--] COMMAND...") }
    let cmdArgs = Array(args[cmdStart..<args.count])
    let command: String
    if cmdArgs.count == 1 {
        command = cmdArgs[0]
    } else {
        command = cmdArgs.map { arg -> String in
            if arg.isEmpty { return "''" }
            let safe = arg.allSatisfy { c in
                c.isLetter || c.isNumber || "-_./:@%+=,".contains(c)
            }
            return safe ? arg : "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
    guard let (code, _) = execControl(file, command: command, streamToStdout: true) else {
        die("\(file) is not running (or agent unavailable)")
    }
    exit(code)

case "cp":
    if args.count < 4 { die("usage: vm-tr cp LOCAL VM.vmtr:GUEST_PATH  |  vm-tr cp VM.vmtr:GUEST_PATH LOCAL") }
    let srcArg = args[2]
    let dstArg = args[3]
    let srcHasColon = srcArg.contains(":")
    let dstHasColon = dstArg.contains(":")
    guard srcHasColon != dstHasColon else {
        die("exactly one of SRC or DST must be VM.vmtr:GUEST_PATH")
    }
    if dstHasColon {
        let parts = dstArg.split(separator: ":", maxSplits: 1).map(String.init)
        let vmFile = parts[0]
        let guestPath = parts[1]
        let absHost = URL(fileURLWithPath: srcArg).standardizedFileURL.path
        guard let reply = sendControl(vmFile, command: "PUT \(guestPath)\t\(absHost)") else {
            die("\(vmFile) is not running")
        }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        print(trimmed)
        if !trimmed.hasPrefix("OK") { exit(1) }
    } else {
        let parts = srcArg.split(separator: ":", maxSplits: 1).map(String.init)
        let vmFile = parts[0]
        let guestPath = parts[1]
        let absHost = URL(fileURLWithPath: dstArg).standardizedFileURL.path
        guard let reply = sendControl(vmFile, command: "GET \(guestPath)\t\(absHost)") else {
            die("\(vmFile) is not running")
        }
        let trimmed = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        print(trimmed)
        if !trimmed.hasPrefix("OK") { exit(1) }
    }

case "run":
    let file = args[2]
    var kernel: String?
    var initrd: String?
    var cmdline = "console=hvc0 root=/dev/nbd0 rw"
    var cpus = 2
    var memoryMB: UInt64 = 1024
    var restoreState = false
    var headless = false
    var portForwards: [PortForward] = []
    var mounts: [DirectoryMount] = []
    var i = 3
    while i < args.count {
        switch args[i] {
        case "--kernel":
            guard i + 1 < args.count else { die("--kernel needs a path") }
            kernel = args[i + 1]; i += 2
        case "--initrd":
            guard i + 1 < args.count else { die("--initrd needs a path") }
            initrd = args[i + 1]; i += 2
        case "--cmdline":
            guard i + 1 < args.count else { die("--cmdline needs a string") }
            cmdline = args[i + 1]; i += 2
        case "--cpus":
            guard i + 1 < args.count, let v = Int(args[i + 1]) else { die("--cpus needs an int") }
            cpus = v; i += 2
        case "--memory":
            guard i + 1 < args.count, let v = UInt64(args[i + 1]) else { die("--memory needs MB") }
            memoryMB = v; i += 2
        case "--port", "-p":
            guard i + 1 < args.count else { die("--port needs HOST:GUEST") }
            let parts = args[i + 1].split(separator: ":")
            guard parts.count == 2, let hp = UInt16(parts[0]), let gp = UInt32(parts[1]) else {
                die("invalid --port '\(args[i + 1])' (expected HOST:GUEST, e.g. 5433:5432)")
            }
            portForwards.append(PortForward(hostPort: hp, guestPort: gp))
            i += 2
        case "--mount", "-v":
            guard i + 1 < args.count else { die("--mount needs HOST_DIR:GUEST_PATH[:ro]") }
            let parts = args[i + 1].split(separator: ":").map(String.init)
            guard parts.count == 2 || (parts.count == 3 && (parts[2] == "ro" || parts[2] == "rw")) else {
                die("invalid --mount '\(args[i + 1])' (expected HOST_DIR:GUEST_PATH[:ro])")
            }
            let absHost = URL(fileURLWithPath: parts[0]).standardizedFileURL.path
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: absHost, isDirectory: &isDir), isDir.boolValue else {
                die("--mount host directory does not exist: \(absHost)")
            }
            let guestPath = parts[1].hasPrefix("/") ? parts[1] : "/\(parts[1])"
            let ro = (parts.count == 3 && parts[2] == "ro")
            mounts.append(DirectoryMount(hostPath: absHost, guestPath: guestPath, readOnly: ro, tag: "vmtr\(mounts.count)"))
            i += 2
        case "--headless":
            headless = true; i += 1
        case "--restore-state":
            restoreState = true; i += 1
        default:
            die("unknown option \(args[i])")
        }
    }
    if let reply = sendControl(file, command: "PING")?.trimmingCharacters(in: .whitespacesAndNewlines),
       reply.hasPrefix("OK") {
        let detail = reply.dropFirst(2).trimmingCharacters(in: .whitespaces)
        let info = detail.isEmpty ? "" : " (\(detail))"
        die("\(file) is already running\(info). Use 'vm-tr exec', 'vm-tr stop', or 'vm-tr branch' to run a parallel clone.")
    }
    let resolvedKernel = kernel ?? resolveAsset("vmlinuz", envVar: "VM_TR_KERNEL")
    guard let k = resolvedKernel else {
        die("kernel not found; pass --kernel VMLINUZ, set VM_TR_KERNEL, or install the release bundle")
    }
    let resolvedInitrd = initrd ?? resolveAsset("initrd.img", envVar: "VM_TR_INITRD")
    let cfg = VMRunConfig(
        vmtrPath: file,
        kernelPath: k,
        initrdPath: resolvedInitrd,
        cmdline: cmdline,
        cpus: cpus,
        memoryMB: memoryMB,
        nbdPort: UInt32(VMTR_NBD_DEFAULT_PORT),
        restoreState: restoreState,
        headless: headless,
        portForwards: portForwards,
        mounts: mounts
    )
    do {
        let runner = try VTRunner(cfg: cfg)
        try runner.run()
    } catch {
        die(error.localizedDescription)
    }

default:
    die("unknown command '\(cmd)'")
}
