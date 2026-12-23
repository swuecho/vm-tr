import SwiftUI
import VmtrHost

@main
struct VMTrApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("fontSize") private var fontSize = 13.0

    var body: some Scene {
        Window("vm-tr", id: "main") {
            MainView(model: delegate.model)
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1240, height: 780)
        .commands { AppCommands(model: delegate.model, fontSize: $fontSize) }
    }
}

struct AppCommands: Commands {
    @ObservedObject var model: AppModel
    @Binding var fontSize: Double

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New VM…") { model.sheet = .newVM }
                .keyboardShortcut("n").disabled(model.folder == nil)
            Button("Open Folder…") { model.chooseFolder() }
                .keyboardShortcut("o")
        }
        CommandGroup(before: .sidebar) {
            Button("Bigger Text") { fontSize = min(24, fontSize + 1) }.keyboardShortcut("+")
            Button("Smaller Text") { fontSize = max(9, fontSize - 1) }.keyboardShortcut("-")
            Button("Actual Size") { fontSize = 13 }.keyboardShortcut("0")
            Divider()
        }
        CommandMenu("VM") {
            Button("Start") { model.start() }
                .keyboardShortcut("r").disabled(!model.canStart)
            Button("Stop") { model.stop() }
                .keyboardShortcut(".").disabled(!model.canStop)
            Divider()
            Button("Take Snapshot…") { model.sheet = .snapshot }
                .keyboardShortcut("s").disabled(!model.canSnapshot)
            Divider()
            Button("Move to Trash…") { model.deleting = model.selected }
                .disabled(!model.canDelete(model.selected))
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        signal(SIGPIPE, SIG_IGN)
        model.openInitialFolder()
    }

    // VMs may outlive the window: closing it quits only when none run from here.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        model.host.liveSessions.isEmpty
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = model.host.liveSessions.count
        guard running > 0 else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = running == 1 ? "Stop 1 running VM and quit?" : "Stop \(running) running VMs and quit?"
        alert.informativeText = "VMs started from this app shut down cleanly first. Their disks are kept."
        alert.addButton(withTitle: "Stop and Quit")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        DispatchQueue.global().async { [host = model.host] in
            host.stopAll(timeout: 8)
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}
