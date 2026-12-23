import Foundation
import CVMtr

/// A VM booted by this process: `vm-tr run FILE` on a pseudo-terminal, whose output is kept for replay
/// and followed by any number of readers.
public final class ConsoleSession {
    public let id = UUID().uuidString
    public let pid: pid_t
    private let master: Int32
    private let cond = NSCondition()
    private var buffer = Data()
    private var dropped = 0 // bytes no longer in `buffer`
    private var ended = false
    private var bootMillis: Int?
    private static let maxBuffer = 1 << 20

    init?(exe: String, args: [String]) {
        var m: Int32 = -1, s: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&m, &s, nil, nil, &size) == 0 else { return nil }

        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }
        for fd in 0...2 { posix_spawn_file_actions_adddup2(&actions, s, Int32(fd)) }
        // Its own session: Ctrl-C in the UI's terminal must not cut the VM off. No other descriptor is inherited.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { sigaddset(&defaults, sig) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))

        var argv: [UnsafeMutablePointer<CChar>?] = ([exe] + args).map { strdup($0) }
        argv.append(nil)
        defer { argv.forEach { free($0) } }
        var child: pid_t = 0
        let rc = posix_spawn(&child, exe, &actions, &attr, argv, environ)
        close(s)
        guard rc == 0 else { close(m); return nil }
        self.pid = child
        self.master = m
        Thread.detachNewThread { self.pump() }
    }

    public var isAlive: Bool { cond.lock(); defer { cond.unlock() }; return !ended }
    public internal(set) var bootMs: Int? {
        get { cond.lock(); defer { cond.unlock() }; return bootMillis }
        set { cond.lock(); bootMillis = newValue; cond.unlock() }
    }

    private func pump() {
        var tmp = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = read(master, &tmp, tmp.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            cond.lock()
            buffer.append(tmp, count: n)
            if buffer.count > Self.maxBuffer {
                let cut = buffer.count - Self.maxBuffer / 2
                buffer = Data(buffer.dropFirst(cut))
                dropped += cut
            }
            cond.broadcast()
            cond.unlock()
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        cond.lock()
        ended = true
        close(master)
        cond.broadcast()
        cond.unlock()
    }

    /// Everything printed so far, and the position after it.
    public func snapshot() -> (Data, Int) {
        cond.lock(); defer { cond.unlock() }
        return (buffer, dropped + buffer.count)
    }

    /// Output after `position`; empty after `wait` seconds without any; nil once the VM has exited.
    public func next(after position: Int, wait: TimeInterval) -> (Data, Int)? {
        cond.lock(); defer { cond.unlock() }
        let deadline = Date().addingTimeInterval(wait)
        while dropped + buffer.count == position {
            if ended { return nil }
            if !cond.wait(until: deadline) { return (Data(), position) }
        }
        return (Data(buffer.dropFirst(max(0, position - dropped))), dropped + buffer.count)
    }

    @discardableResult
    public func send(_ data: Data) -> Bool {
        // A copy: `master` may be closed, and its number reused, while a write blocks.
        cond.lock()
        let fd = ended ? -1 : dup(master)
        cond.unlock()
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return writeAll(fd, data)
    }
}

public func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        var off = 0
        while off < raw.count {
            let w = write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
            if w < 0 && errno == EINTR { continue }
            if w <= 0 { return false }
            off += w
        }
        return true
    }
}

public struct VMError: LocalizedError {
    public enum Kind { case invalid, missing, conflict, failed }
    public let kind: Kind
    public let message: String
    public var errorDescription: String? { message }
}

/// One kept root of a .vmtr file.
public struct VMRoot: Equatable, Identifiable, Sendable {
    public let gen: Int
    public let time: Date
    public let bytes: Int
    public let isHead: Bool
    public let hasRAM: Bool
    public let mark: String
    public var id: Int { gen }
}

public enum VMState: String, Sendable { case running, starting, stopped }

public struct VMInfo: Identifiable {
    public let name: String
    public var state = VMState.stopped
    public var pid: Int?
    /// Set if this process booted the VM, also after it has stopped.
    public var session: ConsoleSession?
    public var diskBytes = 0
    public var roots: [VMRoot] = []
    public var error: String?
    public var id: String { name }
}

/// The .vmtr files of one folder and what runs in them. Changes go through the `vm-tr` command, so
/// they behave, and fail, as they do in a terminal.
public final class VMHost {
    private let exe: String
    private let lock = NSLock()
    private var folder = ""
    private var sessions: [String: ConsoleSession] = [:] // by absolute path

    public init(exe: String) {
        self.exe = exe
    }

    /// Finds the guest's files now, as ./guest is one of the places, and hands them to every `vm-tr run`.
    public static func exportAssets() {
        for (name, variable) in [("vmlinuz", "VM_TR_KERNEL"), ("initrd.img", "VM_TR_INITRD"), ("alpine.vmtr", "VM_TR_ALPINE")] {
            if let path = resolveAsset(name, envVar: variable) {
                setenv(variable, URL(fileURLWithPath: path).standardizedFileURL.path, 1)
            }
        }
    }
    public static var canBoot: Bool { resolveAsset("vmlinuz", envVar: "VM_TR_KERNEL") != nil }
    public static var hasAlpine: Bool { resolveAsset("alpine.vmtr", envVar: "VM_TR_ALPINE") != nil }

    public var dir: String { lock.lock(); defer { lock.unlock() }; return folder }

    /// Makes `dir` the process's folder: names stay relative, as a control socket's path is limited to 104 bytes.
    public func open(_ dir: String) -> Bool {
        let path = URL(fileURLWithPath: dir).standardizedFileURL.path
        guard chdir(path) == 0 else { return false }
        lock.lock(); folder = path; lock.unlock()
        return true
    }

    public func session(_ name: String) -> ConsoleSession? {
        lock.lock(); defer { lock.unlock() }
        return sessions[folder + "/" + name]
    }

    public var liveSessions: [ConsoleSession] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.filter { $0.isAlive }
    }

    /// Stops the VMs booted by this process, waiting at most `timeout` seconds.
    public func stopAll(timeout: TimeInterval) {
        let live = liveSessions
        for s in live { kill(s.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(timeout)
        while live.contains(where: { $0.isAlive }) && Date() < deadline { usleep(20_000) }
    }

    // MARK: Names

    private static func isPlain(_ s: String) -> Bool {
        s.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    /// Only files directly in the folder.
    public static func fileName(_ raw: String) throws -> String {
        guard isPlain(raw), raw.hasSuffix(".vmtr"), raw.utf8.count <= 90 else {
            throw VMError(kind: .invalid, message: "Use letters, digits, dots, dashes and underscores for the VM's name.")
        }
        return raw
    }

    public func existing(_ raw: String) throws -> String {
        let name = try Self.fileName(raw)
        guard FileManager.default.fileExists(atPath: name) else {
            throw VMError(kind: .missing, message: "\(name) is no longer in this folder")
        }
        return name
    }

    private func unused(_ raw: String) throws -> String {
        let name = try Self.fileName(raw)
        if FileManager.default.fileExists(atPath: name) {
            throw VMError(kind: .conflict, message: "\(name) already exists")
        }
        return name
    }

    // MARK: Actions

    /// Runs one vm-tr command and returns what it printed.
    @discardableResult
    private func vmtr(_ args: [String]) throws -> String {
        let proc = Process()
        let pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = pipe
        try proc.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw VMError(kind: .conflict, message: out.split(separator: "\n").last.map(String.init) ?? "vm-tr \(args[0]) failed")
        }
        return out
    }

    /// From the bundled Alpine when `image` is empty.
    public func create(_ raw: String, image: String) throws {
        let name = try unused(raw)
        if image.isEmpty {
            try vmtr(["init", name, "--alpine"])
            return
        }
        guard image.range(of: "^[A-Za-z0-9][A-Za-z0-9._:/@-]*$", options: .regularExpression) != nil else {
            throw VMError(kind: .invalid, message: "That is not an image name (example: python:3.12-alpine).")
        }
        try vmtr(["pull", image, name])
    }

    @discardableResult
    public func start(_ name: String, cpus: Int, memoryMB: Int) throws -> ConsoleSession {
        guard (1...64).contains(cpus), (128...262_144).contains(memoryMB) else {
            throw VMError(kind: .invalid, message: "CPUs or memory out of range")
        }
        lock.lock()
        defer { lock.unlock() }
        let key = folder + "/" + name
        if sessions[key]?.isAlive == true || runningPid(name) != nil {
            throw VMError(kind: .conflict, message: "\(name) is already running")
        }
        let began = DispatchTime.now()
        guard let s = ConsoleSession(exe: exe, args: ["run", name, "--cpus", "\(cpus)", "--memory", "\(memoryMB)"]) else {
            throw VMError(kind: .failed, message: "could not start vm-tr run")
        }
        sessions[key] = s
        Thread.detachNewThread {
            // Booted: the agent answers and its root is the ext4 disk, not the initrd any more.
            let probe = "while read -r _ m t _; do [ \"$m $t\" = '/ ext4' ] && exit 0; done < /proc/mounts; exit 1"
            for _ in 0..<1200 where s.isAlive {
                if let (code, _) = execControl(name, command: probe, streamToStdout: false, timeout: 2), code == 0 {
                    s.bootMs = Int((DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1_000_000)
                    return
                }
                usleep(25_000)
            }
        }
        return s
    }

    public func stop(_ name: String) throws { try vmtr(["stop", name]) }

    public func mark(_ name: String, as mark: String) throws {
        guard Self.isPlain(mark), mark.utf8.count < 64 else {
            throw VMError(kind: .invalid, message: "Use letters, digits, dots, dashes and underscores for the snapshot's name.")
        }
        try vmtr(["mark", name, mark])
    }

    public func branch(_ name: String, to raw: String, gen: Int) throws {
        try vmtr(["branch", name, try unused(raw), String(gen)])
    }

    public func rewind(_ name: String, to gen: Int) throws { try vmtr(["set-head", name, String(gen)]) }

    /// Moves a stopped VM, snapshots included, to the Trash.
    public func delete(_ name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let key = folder + "/" + name
        // Whatever has the file open holds its lock, also a run without a control socket.
        let fd = Darwin.open(name, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw VMError(kind: .failed, message: "\(name): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        guard sessions[key]?.isAlive != true, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw VMError(kind: .conflict, message: "\(name) is in use. Stop the VM first.")
        }
        do { try FileManager.default.trashItem(at: URL(fileURLWithPath: key), resultingItemURL: nil) } catch {
            throw VMError(kind: .failed, message: "Could not move \(name) to the Trash: \(error.localizedDescription)")
        }
        sessions[key] = nil
    }

    public func exec(_ name: String, _ command: String) throws -> (code: Int, output: String) {
        guard !command.isEmpty, !command.contains("\n") else {
            throw VMError(kind: .invalid, message: "command must be one line")
        }
        guard let (code, out) = execControl(name, command: command, streamToStdout: false, timeout: 30, limit: 1 << 20) else {
            throw VMError(kind: .conflict, message: "\(name) is not running")
        }
        return (Int(code), String(decoding: out, as: UTF8.self))
    }

    /// The guest cannot see a window's size over its serial console, so it is told.
    public func setTerminalSize(_ name: String, rows: Int, cols: Int) throws {
        let stty = "stty -F /dev/hvc0 rows \(rows) cols \(cols) 2>/dev/null"
        _ = try exec(name, "\(stty) || /bin/busybox \(stty) || /sbin/vmtr/busybox \(stty)")
    }

    public func usage(_ name: String) throws -> VMUsage {
        guard let usage = VMUsage(try exec(name, VMUsage.command).output) else {
            throw VMError(kind: .failed, message: "\(name) did not report its usage")
        }
        return usage
    }

    // MARK: State

    private func runningPid(_ name: String) -> Int? {
        guard let reply = sendControl(name, command: "PING")?.trimmingCharacters(in: .whitespacesAndNewlines),
              reply.hasPrefix("OK pid=") else { return nil }
        return Int(reply.dropFirst("OK pid=".count))
    }

    public func list() -> [VMInfo] {
        ((try? FileManager.default.contentsOfDirectory(atPath: ".")) ?? [])
            .filter { (try? Self.fileName($0)) != nil }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map(describe)
    }

    private func describe(_ name: String) -> VMInfo {
        var vm = VMInfo(name: name)
        vm.session = session(name)
        vm.pid = runningPid(name)
        vm.state = vm.pid != nil ? .running : (vm.session?.isAlive == true ? .starting : .stopped)
        var st = stat()
        if stat(name, &st) == 0 { vm.diskBytes = Int(st.st_blocks) * 512 }
        var ents: UnsafeMutablePointer<VmtrRootEnt>?
        var count: UInt32 = 0
        var head: UInt32 = 0
        var err = [CChar](repeating: 0, count: 256)
        guard vmtr_list_roots(name, &ents, &count, &head, &err, err.count) == 0 else {
            vm.error = String(cString: err)
            return vm
        }
        defer { free(ents) }
        vm.roots = (0..<Int(count)).compactMap { i in
            guard let e = ents?[i] else { return nil }
            var mark = e.name
            return VMRoot(
                gen: Int(e.gen), time: Date(timeIntervalSince1970: Double(e.time_us) / 1_000_000),
                bytes: Int(e.live_blocks) * 8192, isHead: e.blk == head, hasRAM: (e.flags & VMTR_ROOT_HAS_STATE) != 0,
                mark: withUnsafePointer(to: &mark) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
                })
        }
        return vm
    }
}

/// Counters read from a guest's /proc; two of them make rates.
public struct VMUsage: Encodable, Sendable {
    public struct Process: Encodable, Sendable {
        public let pid: Int
        public let name: String
        public let ticks: Int
        public let rss: Int
    }
    public let up: Double
    public let total: Int, idle: Int, cores: Int
    public let memTotal: Int, memUsed: Int
    public let rx: Int, tx: Int
    public let processes: [Process]

    /// Shell and cat only, so that it works in any image; the sampler's own processes are left out.
    static let command = "echo $$; cat /proc/uptime; echo @; cat /proc/stat; echo @; cat /proc/meminfo; echo @; "
        + "cat /proc/net/dev; echo @; cat /proc/[0-9]*/stat 2>/dev/null"

    init?(_ text: String) {
        let parts = text.components(separatedBy: "\n@\n")
        guard parts.count == 5 else { return nil }
        let first = parts[0].split(whereSeparator: \.isWhitespace)
        guard first.count == 3, let up = Double(first[1]) else { return nil }
        let own = String(first[0])
        self.up = up

        let stat = parts[1].split(separator: "\n").filter { $0.hasPrefix("cpu") }
        let ticks = stat.first?.split(separator: " ").dropFirst().prefix(8).compactMap { Int($0) } ?? []
        guard ticks.count == 8 else { return nil }
        total = ticks.reduce(0, +)
        idle = ticks[3] + ticks[4]
        cores = stat.count - 1

        func kilobytes(_ key: String) -> Int {
            parts[2].split(separator: "\n").first { $0.hasPrefix(key + ":") }
                .flatMap { $0.split(separator: " ").dropFirst().first }.flatMap { Int($0) } ?? 0
        }
        memTotal = kilobytes("MemTotal") * 1024
        memUsed = memTotal - kilobytes("MemAvailable") * 1024

        var received = 0, sent = 0
        for line in parts[3].split(separator: "\n") {
            let halves = line.split(separator: ":", maxSplits: 1)
            guard halves.count == 2, halves[0].trimmingCharacters(in: .whitespaces) != "lo" else { continue }
            let f = halves[1].split(separator: " ").compactMap { Int($0) }
            guard f.count >= 9 else { continue }
            received += f[0]
            sent += f[8]
        }
        rx = received
        tx = sent

        processes = parts[4].split(separator: "\n").compactMap { line in
            guard let open = line.firstIndex(of: "("), let close = line.lastIndex(of: ")"), open < close else { return nil }
            let pid = line[..<open].trimmingCharacters(in: .whitespaces)
            let f = line[line.index(after: close)...].split(separator: " ")
            // Virtual size 0: a kernel thread.
            guard f.count > 21, pid != own, f[1] != own, f[20] != "0",
                  let id = Int(pid), let user = Int(f[11]), let system = Int(f[12]), let pages = Int(f[21]) else { return nil }
            return Process(pid: id, name: String(line[line.index(after: open)..<close]), ticks: user + system, rss: pages * 4096)
        }
    }
}
