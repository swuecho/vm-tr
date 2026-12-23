import Charts
import SwiftUI
import VmtrHost

struct MainView: View {
    @ObservedObject var model: AppModel
    @AppStorage("inspector") private var showInspector = true
    @State private var rewinding: VMRoot?

    var body: some View {
        NavigationSplitView {
            List(model.vms, selection: $model.selection) { vm in
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(vm.name.vmTitle).lineLimit(1)
                        Text("\(model.busy[vm.name] ?? vm.state.title), \(bytes(Double(vm.diskBytes))) on disk")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                } icon: {
                    Image(systemName: vm.state == .stopped ? "circle" : "circle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(vm.state == .running ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .accessibilityHidden(true)
                }
                .padding(.vertical, 2)
                .contextMenu {
                    Button(vm.state == .stopped ? "Move to Trash…" : "Move to Trash (stop the VM first)") { model.deleting = vm }
                        .disabled(!model.canDelete(vm))
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            .safeAreaInset(edge: .bottom) {
                if let folder = model.folder {
                    Button { model.chooseFolder() } label: {
                        Label((folder as NSString).abbreviatingWithTildeInPath, systemImage: "folder").lineLimit(1).truncationMode(.head)
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    .help("Open another folder")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
            }
            .toolbar {
                Button { model.sheet = .newVM } label: { Label("New VM", systemImage: "plus") }
                    .help("New VM").disabled(model.folder == nil)
            }
        } detail: {
            detail
        }
        .sheet(item: $model.sheet) { sheet in
            switch sheet {
            case .newVM: NewVMSheet(model: model)
            case .snapshot: if let vm = model.selected { SnapshotSheet(model: model, vm: vm) }
            case .branch(let root): if let vm = model.selected { BranchSheet(model: model, vm: vm, root: root) }
            }
        }
        .confirmationDialog("Move \(model.deleting?.name.vmTitle ?? "") to the Trash?", isPresented: Binding(get: { model.deleting != nil }, set: { if !$0 { model.deleting = nil } }), presenting: model.deleting) { vm in
            Button("Move to Trash", role: .destructive) { model.delete(vm) }
        } message: { _ in
            Text("This takes the VM's disk and all its snapshots. You can put it back from the Trash.")
        }
        .alert("That did not work", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK") {}
        } message: { Text(model.error ?? "") }
    }

    @ViewBuilder private var detail: some View {
        if model.folder == nil {
            ContentUnavailableView {
                Label("No folder open", systemImage: "folder")
            } description: {
                Text("Choose the folder that holds your .vmtr files, or an empty one for new VMs.")
            } actions: { Button("Open Folder…") { model.chooseFolder() } }
        } else if let vm = model.selected {
            VMView(model: model, vm: vm)
                .inspector(isPresented: $showInspector) {
                    InspectorView(model: model, vm: vm, rewinding: $rewinding)
                        .inspectorColumnWidth(min: 240, ideal: 280, max: 400)
                }
                .toolbar {
                    if vm.state == .stopped {
                        Button { model.start() } label: { Label("Start", systemImage: "play.fill") }
                            .help("Start").disabled(!model.canStart)
                    } else {
                        Button { model.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                            .help("Stop").disabled(!model.canStop)
                    }
                    Button { model.sheet = .snapshot } label: { Label("Take Snapshot", systemImage: "camera") }
                        .help("Take a snapshot").disabled(!model.canSnapshot)
                    Button { showInspector.toggle() } label: { Label("Details", systemImage: "sidebar.trailing") }
                        .help("Show or hide processes and snapshots")
                }
                .confirmationDialog("Rewind to \(rewinding?.title ?? "")?", isPresented: Binding(get: { rewinding != nil }, set: { if !$0 { rewinding = nil } }), presenting: rewinding) { root in
                    Button("Rewind") { model.rewind(vm, to: root) }
                } message: { _ in
                    Text("The next start uses the disk as it was then. Newer snapshots are kept, so you can return to them.")
                }
        } else {
            ContentUnavailableView {
                Label("No VMs in this folder", systemImage: "desktopcomputer")
            } description: { Text("Create one, or open another folder.") } actions: {
                Button("New VM…") { model.sheet = .newVM }
            }
        }
    }
}

struct VMView: View {
    @ObservedObject var model: AppModel
    let vm: VMInfo
    @AppStorage("fontSize") private var fontSize = 13.0
    @AppStorage("cpus") private var cpus = 2
    @AppStorage("memory") private var memory = 1024

    var body: some View {
        VStack(spacing: 0) {
            if let error = vm.error {
                Label(error, systemImage: "exclamationmark.triangle").frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            Group {
                if vm.state == .stopped && model.busy[vm.name] == nil { startBar } else { UsageBar(model: model, vm: vm) }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            if let console = model.console(for: vm) {
                ConsoleView(console: console, fontSize: fontSize, booted: vm.session?.bootMs != nil)
            } else if vm.state == .running {
                CommandView(model: model, vm: vm).id(vm.name)
            } else if VMHost.canBoot {
                ContentUnavailableView("Not running", systemImage: "terminal", description: Text("The VM's console appears here once it starts."))
                    .frame(maxHeight: .infinity)
            } else {
                ContentUnavailableView("No guest kernel found", systemImage: "exclamationmark.triangle",
                    description: Text("VMs cannot boot without vmlinuz and initrd.img. Install the vm-tr release, then reopen this app."))
                    .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .navigationTitle(vm.name.vmTitle)
        .navigationSubtitle((model.busy[vm.name] ?? vm.state.title) + (vm.pid.map { ", process \($0)" } ?? ""))
    }

    private var startBar: some View {
        HStack(spacing: 16) {
            Picker("CPUs", selection: $cpus) { ForEach([1, 2, 4, 8], id: \.self) { Text("\($0)").tag($0) } }.fixedSize()
            Picker("Memory", selection: $memory) {
                ForEach([512, 1024, 2048, 4096, 8192], id: \.self) { Text($0 < 1024 ? "\($0) MB" : "\($0 / 1024) GB").tag($0) }
            }.fixedSize()
            Button("Start") { model.start() }.buttonStyle(.borderedProminent).disabled(!model.canStart)
            Spacer()
            if vm.session != nil { Text("Output of the last run").foregroundStyle(.secondary) }
        }
        .frame(height: 58)
    }
}

struct UsageBar: View {
    @ObservedObject var model: AppModel
    let vm: VMInfo

    var body: some View {
        let u = model.usage
        HStack(alignment: .top, spacing: 24) {
            Meter(title: "CPU", value: u.history.last.map { "\(Int($0.cpu.rounded()))%" }, detail: u.last.map { "of \($0.cores) core\($0.cores == 1 ? "" : "s")" },
                  history: u.history, max: 100, read: \.cpu) { "\(Int($0.rounded()))%" }
            Meter(title: "Memory", value: u.last.map { bytes(Double($0.memUsed)) }, detail: u.last.map { "of \(bytes(Double($0.memTotal)))" },
                  history: u.history, max: Double(u.last?.memTotal ?? 1), read: \.memory, format: bytes)
            fact("Booted in", vm.session?.bootMs.map { String(format: "%.2f s", Double($0) / 1000) })
            fact("Uptime", u.last.map { Duration.seconds(Int($0.up)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2)) })
            fact("Network in / out", u.received.map { "\(bytes($0)) / \(bytes(u.sent ?? 0))" })
        }
        .frame(height: 58)
    }

    private func fact(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value ?? "–").font(.title3.weight(.medium)).monospacedDigit()
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// A value with its last three minutes behind it; pointing at the chart reads an earlier one.
struct Meter: View {
    let title: String
    let value: String?
    let detail: String?
    let history: [UsageSample]
    let max: Double
    let read: KeyPath<UsageSample, Double>
    let format: (Double) -> String
    @State private var pointed: Int?

    var body: some View {
        let hit = pointed.flatMap { id in history.min { abs($0.id - id) < abs($1.id - id) } }
        let end = history.last?.id ?? 90
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Text(hit.map { format($0[keyPath: read]) } ?? value ?? "–").font(.title3.weight(.medium)).monospacedDigit()
                Text(hit.map { "\(Int(Date().timeIntervalSince($0.time))) s ago" } ?? detail ?? " ").font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
            Chart(history) { s in
                AreaMark(x: .value("Sample", s.id), y: .value(title, s[keyPath: read])).foregroundStyle(.blue.opacity(0.12))
                LineMark(x: .value("Sample", s.id), y: .value(title, s[keyPath: read])).foregroundStyle(.blue).lineStyle(.init(lineWidth: 2, lineCap: .round))
                if let hit, hit.id == s.id { RuleMark(x: .value("Sample", s.id)).foregroundStyle(.secondary).lineStyle(.init(lineWidth: 1)) }
            }
            .chartXScale(domain: (end - 89)...Swift.max(end, end - 88))
            .chartYScale(domain: 0...max)
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartPlotStyle { $0.overlay(alignment: .bottom) { Rectangle().fill(.quaternary).frame(height: 1) } }
            .chartOverlay { proxy in
                Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                    if case .active(let at) = phase { pointed = proxy.value(atX: at.x, as: Int.self) } else { pointed = nil }
                }
            }
            .frame(minWidth: 50, maxWidth: .infinity)
            .accessibilityLabel("\(title) history")
        }
    }
}

/// For a VM started outside the app, whose console belongs to that terminal.
struct CommandView: View {
    @ObservedObject var model: AppModel
    let vm: VMInfo
    @State private var command = ""
    @State private var output = ""
    @State private var running = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This VM was started outside the app, so its console is in that terminal. You can still run commands in it.")
                .foregroundStyle(.secondary)
            HStack {
                TextField("Command", text: $command, prompt: Text("uname -a")).font(.body.monospaced()).onSubmit(run)
                Button("Run", action: run).disabled(running || command.isEmpty)
            }
            ScrollView {
                Text(output).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func run() {
        guard !running, !command.isEmpty else { return }
        running = true
        let text = command
        model.exec(vm.name, text) { output = "$ \(text)\n\($0)"; running = false }
    }
}

struct InspectorView: View {
    @ObservedObject var model: AppModel
    let vm: VMInfo
    @Binding var rewinding: VMRoot?

    var body: some View {
        List {
            Section("Processes") {
                if vm.state != .running || model.usage.last == nil {
                    Text(vm.state == .stopped ? "None while the VM is stopped" : "Waiting for the VM…").foregroundStyle(.secondary)
                }
                ForEach(vm.state == .running ? Array(model.usage.processes.prefix(12)) : []) { p in
                    HStack {
                        Text(p.name).font(.callout.monospaced()).lineLimit(1).help("\(p.name), pid \(p.pid)")
                        Spacer()
                        Text(p.cpu.map { "\(Int($0.rounded()))%" } ?? "–").frame(width: 44, alignment: .trailing)
                        Text(bytes(Double(p.memory))).foregroundStyle(.secondary).frame(width: 66, alignment: .trailing)
                    }
                    .font(.callout).monospacedDigit()
                }
            }
            Section("Snapshots") {
                ForEach(vm.roots.sorted { $0.gen > $1.gen }) { root in
                    HStack(alignment: .top) {
                        Image(systemName: root.isHead ? "circle.inset.filled" : "circle").font(.caption).foregroundStyle(.secondary).padding(.top, 3).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(root.title)
                            Text(root.isHead ? "Current, \(bytes(Double(root.bytes)))" : bytes(Double(root.bytes))).font(.caption).foregroundStyle(.secondary)
                            Text(root.time.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if root.bytes > 0 { // an empty disk has nothing to boot from
                            Menu { actions(root) } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .accessibilityLabel("Actions for \(root.title)")
                        }
                    }
                    .contextMenu { if root.bytes > 0 { actions(root) } }
                }
            }
        }
    }

    @ViewBuilder private func actions(_ root: VMRoot) -> some View {
        Button("Branch into New VM…") { model.sheet = .branch(root) }
        if !root.isHead {
            Button(vm.state == .stopped ? "Rewind to This…" : "Rewind to This (stop the VM first)") { rewinding = root }
                .disabled(vm.state != .stopped || model.busy[vm.name] != nil)
        }
    }
}

extension VMRoot {
    var title: String { !mark.isEmpty ? mark : bytes == 0 ? "Empty disk" : "Root \(gen)" }
}

extension VMState {
    var title: String { rawValue.capitalized }
}
