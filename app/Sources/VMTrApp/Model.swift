import AppKit
import SwiftUI
import VmtrHost

struct UsageSample: Identifiable {
    let id: Int
    let time: Date
    let cpu: Double // percent of all cores
    let memory: Double // bytes
}

struct ProcessRow: Identifiable {
    let pid: Int
    var id: String { "pid \(pid)" } // unlike a snapshot's, which is in the same list
    let name: String
    let cpu: Double? // percent of one core
    let memory: Int
}

/// The selected VM's usage; empty until two samples make rates.
struct LiveUsage {
    var last: VMUsage?
    var history: [UsageSample] = []
    var processes: [ProcessRow] = []
    var received: Double?
    var sent: Double?
    private var count = 0

    mutating func add(_ now: VMUsage) {
        var before: [Int: Int] = [:]
        if let last, now.up > last.up {
            let seconds = now.up - last.up
            for p in last.processes { before[p.pid] = p.ticks }
            let busy = 1 - Double(now.idle - last.idle) / Double(max(1, now.total - last.total))
            received = Double(now.rx - last.rx) / seconds
            sent = Double(now.tx - last.tx) / seconds
            count += 1
            history.append(UsageSample(id: count, time: Date(), cpu: min(100, max(0, busy * 100)), memory: Double(now.memUsed)))
            if history.count > 90 { history.removeFirst() }
            processes = now.processes.map { p in
                ProcessRow(pid: p.pid, name: p.name, cpu: before[p.pid].map { max(0, Double(p.ticks - $0) / seconds) }, memory: p.rss)
            }
        } else {
            processes = now.processes.map { ProcessRow(pid: $0.pid, name: $0.name, cpu: nil, memory: $0.rss) }
        }
        processes.sort { ($0.cpu ?? 0, $0.memory) > ($1.cpu ?? 0, $1.memory) }
        last = now
    }
}

enum Sheet: Identifiable {
    case newVM, snapshot, branch(VMRoot)
    var id: String {
        switch self {
        case .newVM: return "new"
        case .snapshot: return "snapshot"
        case .branch(let r): return "branch\(r.gen)"
        }
    }
}

final class AppModel: ObservableObject {
    let host: VMHost
    @Published var folder: String?
    @Published var vms: [VMInfo] = []
    @Published var selection: String? { didSet { if selection != oldValue { usage = LiveUsage(); sample() } } }
    @Published var usage = LiveUsage()
    @Published var busy: [String: String] = [:]
    @Published var sheet: Sheet?
    @Published var error: String?
    @Published var deleting: VMInfo? // waiting for the user to confirm
    private var consoles: [String: Console] = [:] // by session
    private var timers: [Timer] = []
    private var listing = false, sampling = false
    private let work = DispatchQueue(label: "vmtr.app.work", attributes: .concurrent)

    init() {
        // In vm-tr.app the command is in Resources; VM_TR_BIN is for running the app from its build folder.
        let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/vm-tr").path ?? ""
        host = VMHost(exe: ProcessInfo.processInfo.environment["VM_TR_BIN"] ?? bundled)
        VMHost.exportAssets()
    }

    var selected: VMInfo? { vms.first { $0.name == selection } }
    private var isIdle: Bool { selection.map { busy[$0] == nil } ?? false }
    var canStart: Bool { isIdle && selected?.state == .stopped && VMHost.canBoot }
    var canStop: Bool { isIdle && selected?.state == .running }
    var canSnapshot: Bool { isIdle && selected != nil && selected?.state != .starting }

    // MARK: Folder

    func openInitialFolder() {
        // Also set by `open vm-tr.app --args -folder PATH`; a bare path would count as a document to open.
        if let dir = UserDefaults.standard.string(forKey: "folder") { open(dir) }
        timers = [
            Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in self?.refresh() },
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.sample() },
        ]
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Open"
        panel.message = "Choose the folder that holds your .vmtr files."
        if panel.runModal() == .OK, let url = panel.url { open(url.path) }
    }

    private func open(_ dir: String) {
        // Actions name files relative to the folder.
        guard busy.isEmpty else { error = "Wait for the current action to finish, then change folder."; return }
        guard host.open(dir) else { error = "Cannot open the folder \(dir)."; return }
        folder = host.dir
        UserDefaults.standard.set(host.dir, forKey: "folder")
        vms = []
        selection = nil
        refresh()
    }

    // MARK: State

    func refresh(then: (() -> Void)? = nil) {
        guard let folder else { return }
        if listing && then == nil { return }
        listing = true
        work.async { [host] in
            let list = host.list()
            DispatchQueue.main.async {
                self.listing = false
                guard self.folder == folder else { return }
                let pid = self.selected?.pid
                self.vms = list
                if self.selected == nil { self.selection = (list.first { $0.state == .running } ?? list.first)?.name }
                if self.selected?.pid != pid { self.usage = LiveUsage(); self.sample() }
                then?()
            }
        }
    }

    private func sample() {
        guard !sampling, let vm = selected, vm.state == .running, busy[vm.name] == nil,
              NSApp?.windows.contains(where: { $0.occlusionState.contains(.visible) }) ?? false else { return }
        sampling = true
        work.async { [host] in
            let now = try? host.usage(vm.name)
            DispatchQueue.main.async {
                self.sampling = false
                guard let now, self.selected?.name == vm.name, self.selected?.pid == vm.pid else { return }
                let first = self.usage.last == nil
                self.usage.add(now)
                if first { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.sample() } } // rates need two
            }
        }
    }

    /// The console of a VM booted here, live or as its last run left it.
    func console(for vm: VMInfo) -> Console? {
        guard let s = vm.session, s.isAlive || vm.state == .stopped else { return nil }
        if let known = consoles[s.id] { return known }
        let name = vm.name
        let console = Console(session: s) { [host, work] rows, cols in
            work.async { try? host.setTerminalSize(name, rows: rows, cols: cols) }
        }
        consoles[s.id] = console
        return console
    }

    // MARK: Actions

    /// Runs `action` off the main thread, then waits until the listed VM is `settled`.
    private func perform(_ name: String, _ word: String, settled: @escaping (VMInfo) -> Bool, _ action: @escaping (VMHost) throws -> Void) {
        busy[name] = word
        work.async { [host] in
            var failure: String?
            do {
                try action(host)
                for _ in 0..<100 {
                    guard let vm = host.list().first(where: { $0.name == name }), !settled(vm) else { break }
                    usleep(100_000)
                }
            } catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                self.busy[name] = nil
                if let failure { self.error = failure }
                self.refresh()
            }
        }
    }

    func start() {
        guard canStart, let vm = selected else { return }
        let d = UserDefaults.standard
        let cpus = d.object(forKey: "cpus") as? Int ?? 2, memory = d.object(forKey: "memory") as? Int ?? 1024
        if let old = vm.session { consoles[old.id] = nil }
        perform(vm.name, "Starting", settled: { $0.session?.bootMs != nil || $0.state == .stopped }) {
            try $0.start(vm.name, cpus: cpus, memoryMB: memory)
        }
    }

    func stop() {
        guard canStop, let vm = selected else { return }
        perform(vm.name, "Stopping", settled: { $0.state == .stopped }) { try $0.stop(vm.name) }
    }

    func rewind(_ vm: VMInfo, to root: VMRoot) {
        perform(vm.name, "Rewinding", settled: { _ in true }) { try $0.rewind(vm.name, to: root.gen) }
    }

    func canDelete(_ vm: VMInfo?) -> Bool { vm.map { $0.state == .stopped && busy[$0.name] == nil } ?? false }

    func delete(_ vm: VMInfo) {
        if let s = vm.session { consoles[s.id] = nil }
        perform(vm.name, "Deleting", settled: { _ in true }) { try $0.delete(vm.name) }
    }

    /// For sheets, which show the failure themselves. Selects `select` when done.
    func run(select: String? = nil, _ action: @escaping (VMHost) throws -> Void, done: @escaping (String?) -> Void) {
        let key = "sheet"
        busy[key] = ""
        work.async { [host] in
            var failure: String?
            do { try action(host) } catch { failure = error.localizedDescription }
            DispatchQueue.main.async {
                self.busy[key] = nil
                if failure == nil { self.refresh { if let select { self.selection = select } } }
                done(failure)
            }
        }
    }

    func exec(_ name: String, _ command: String, done: @escaping (String) -> Void) {
        work.async { [host] in
            var text = ""
            do {
                let r = try host.exec(name, command)
                text = r.output + (r.code == 0 ? "" : "[exit code \(r.code)]")
            } catch { text = error.localizedDescription }
            DispatchQueue.main.async { done(text) }
        }
    }

    func unusedName(_ base: String) -> String {
        var i = 1
        while vms.contains(where: { $0.name == "\(base)-\(i).vmtr" }) { i += 1 }
        return "\(base)-\(i)"
    }
}

extension String {
    var vmFile: String { hasSuffix(".vmtr") ? self : self + ".vmtr" }
    var vmTitle: String { hasSuffix(".vmtr") ? String(dropLast(5)) : self }
}

func bytes(_ n: Double) -> String { fmtBytes(UInt64(max(0, n))) }
