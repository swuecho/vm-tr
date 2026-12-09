import Foundation
import CVMtr

let vmtrVersion = "0.1.0"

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

func sendControl(_ vmtrPath: String, command: String) -> String? {
    let ctlPath = vmtrPath + ".ctl"
    guard FileManager.default.fileExists(atPath: ctlPath) else { return nil }
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }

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
    guard rc == 0 else { return nil }

    let msg = command + "\n"
    _ = msg.withCString { write(fd, $0, strlen($0)) }
    var buf = [UInt8](repeating: 0, count: 512)
    let n = read(fd, &buf, buf.count)
    guard n > 0 else { return nil }
    return String(bytes: buf[0..<n], encoding: .utf8)
}

func printUsage() -> Never {
    fputs("""
    usage: vm-tr init FILE [--size SIZE | --alpine]
           vm-tr import RAW.img FILE
           vm-tr export FILE RAW.img [GEN|MARK]
           vm-tr run FILE [--kernel VMLINUZ] [--initrd INITRD] [--cpus N] [--memory MB] [--port HOST:GUEST]... [--headless] [--cmdline STR] [--restore-state]
           vm-tr status FILE
           vm-tr mark FILE NAME [--with-ram]
           vm-tr stop FILE
           vm-tr roots FILE
           vm-tr set-head FILE GEN|MARK
           vm-tr branch SRC DST [GEN|MARK]
           vm-tr drop FILE GEN|MARK
           vm-tr gc FILE
           vm-tr fsck FILE
           vm-tr --version

    """, stderr)
    exit(1)
}

let args = CommandLine.arguments
if args.count >= 2 && (args[1] == "--version" || args[1] == "-V" || args[1] == "version") {
    print("vm-tr \(vmtrVersion)")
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
        case "--headless":
            headless = true; i += 1
        case "--restore-state":
            restoreState = true; i += 1
        default:
            die("unknown option \(args[i])")
        }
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
        portForwards: portForwards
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
