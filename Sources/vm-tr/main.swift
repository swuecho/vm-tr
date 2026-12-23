import Foundation
import Virtualization
import CVMtr
import VmtrHost

func printUsage() -> Never {
    fputs("""
    usage: vm-tr init FILE [--size SIZE | --alpine]
           vm-tr pull IMAGE [OUT.vmtr] [--size SIZE] [--kernel VMLINUZ] [--initrd INITRD]
           vm-tr import RAW.img FILE
           vm-tr export FILE RAW.img [GEN|MARK]
           vm-tr run FILE [--kernel VMLINUZ] [--initrd INITRD] [--cpus N] [--memory MB] [--port HOST:GUEST]... [--mount HOST:GUEST[:ro]]... [--disk RAW.img[:ro]]...
                          [--init GUEST_PATH] [--host-loopback] [--mac ADDR] [--stop-timeout SECONDS] [--headless] [--cmdline STR] [--restore-state]
           vm-tr run --disk RAW.img[:ro] [OPTIONS]   (no .vmtr file: boots the first raw disk, or --init)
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
           vm-tr ui [DIR] [--port PORT] [--no-open]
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
if args.count >= 2 && args[1] == "ui" {
    var dir = "."
    var port: UInt16 = 7070
    var openBrowser = true
    var i = 2
    while i < args.count {
        if args[i] == "--port" {
            guard i + 1 < args.count, let v = UInt16(args[i + 1]), v > 0 else { die("--port needs a port number") }
            port = v; i += 2
        } else if args[i] == "--no-open" {
            openBrowser = false; i += 1
        } else if !args[i].hasPrefix("-") {
            dir = args[i]; i += 1
        } else {
            die("unknown option \(args[i])")
        }
    }
    guard let selfExe = Bundle.main.executableURL?.path else {
        die("could not resolve vm-tr executable path")
    }
    VmtrUI(selfExe: selfExe, dir: dir, port: port).run(openBrowser: openBrowser)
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
            if (e.flags & VMTR_ROOT_AUTOSAVE) != 0 { info.append("autosave") }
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
    let file: String? = args[2].hasPrefix("-") ? nil : args[2]
    var kernel: String?
    var initrd: String?
    var cmdline = "console=hvc0 root=/dev/nbd0 rw"
    var cpus = 2
    var memoryMB: UInt64 = 1024
    var restoreState = false
    var headless = false
    var portForwards: [PortForward] = []
    var mounts: [DirectoryMount] = []
    var disks: [RawDisk] = []
    var initScript: String?
    var hostLoopback = false
    var macAddress: String?
    var stopTimeout = 3.0
    var i = file == nil ? 2 : 3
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
        case "--disk":
            guard i + 1 < args.count else { die("--disk needs RAW.img[:ro]") }
            let ro = args[i + 1].hasSuffix(":ro")
            let path = ro ? String(args[i + 1].dropLast(3)) : args[i + 1]
            guard FileManager.default.fileExists(atPath: path) else { die("--disk image does not exist: \(path)") }
            disks.append(RawDisk(path: path, readOnly: ro))
            i += 2
        case "--init":
            guard i + 1 < args.count, args[i + 1].hasPrefix("/"), !args[i + 1].contains(" ") else {
                die("--init needs the script's absolute path in the guest, inside a --mount")
            }
            initScript = args[i + 1]; i += 2
        case "--host-loopback":
            hostLoopback = true; i += 1
        case "--mac":
            guard i + 1 < args.count, VZMACAddress(string: args[i + 1]) != nil else { die("--mac needs an address like 02:00:00:00:00:01") }
            macAddress = args[i + 1]; i += 2
        case "--stop-timeout":
            guard i + 1 < args.count, let v = Double(args[i + 1]), v >= 0 else { die("--stop-timeout needs seconds (0: no limit)") }
            stopTimeout = v; i += 2
        case "--headless":
            headless = true; i += 1
        case "--restore-state":
            restoreState = true; i += 1
        default:
            die("unknown option \(args[i])")
        }
    }
    if file == nil {
        if disks.isEmpty { die("run needs a .vmtr FILE or at least one --disk") }
        if restoreState { die("--restore-state needs a .vmtr FILE") }
    }
    if let file = file, let reply = sendControl(file, command: "PING")?.trimmingCharacters(in: .whitespacesAndNewlines),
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
        mounts: mounts,
        disks: disks,
        initScript: initScript,
        hostLoopback: hostLoopback,
        macAddress: macAddress,
        stopTimeout: stopTimeout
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
