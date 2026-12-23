import AppKit
import SwiftTerm
import SwiftUI
import VmtrHost

/// The terminal of one run of a VM. It lives as long as the run is shown anywhere, so switching
/// between VMs loses neither scrollback nor a selection.
final class Console: NSObject, TerminalViewDelegate {
    let view: TerminalView
    private let session: ConsoleSession
    private let resized: (Int, Int) -> Void
    private let input = DispatchQueue(label: "vmtr.app.input")
    private var replaying = false
    private var told: (Int, Int)?

    init(session: ConsoleSession, resized: @escaping (_ rows: Int, _ cols: Int) -> Void) {
        self.session = session
        self.resized = resized
        view = TerminalView(frame: CGRect(x: 0, y: 0, width: 800, height: 480), font: .monospacedSystemFont(ofSize: 13, weight: .regular))
        super.init()
        view.nativeBackgroundColor = NSColor(srgbRed: 0.075, green: 0.086, blue: 0.082, alpha: 1)
        view.nativeForegroundColor = NSColor(srgbRed: 0.84, green: 0.86, blue: 0.85, alpha: 1)
        view.optionAsMetaKey = false // Option types characters on many keyboards
        view.terminalDelegate = self
        view.setAccessibilityLabel("Console")

        // The terminal must not answer queries that are part of the replay.
        let (past, end) = session.snapshot()
        replaying = true
        view.feed(byteArray: [UInt8](past)[...])
        replaying = false
        Thread.detachNewThread { [weak self] in
            var position = end
            while let (chunk, now) = session.next(after: position, wait: 10) {
                position = now
                if chunk.isEmpty { if self == nil { return }; continue }
                let bytes = [UInt8](chunk)
                DispatchQueue.main.sync { self?.view.feed(byteArray: bytes[...]) }
            }
        }
    }

    /// Tells the guest the size once it can take it: called again when the VM has booted.
    func tellSize() {
        let t = view.getTerminal()
        guard session.isAlive, session.bootMs != nil, told ?? (0, 0) != (t.rows, t.cols), t.cols > 1 else { return }
        told = (t.rows, t.cols)
        resized(t.rows, t.cols)
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard !replaying else { return }
        let bytes = Data(data)
        input.async { [session] in session.send(bytes) }
    }
    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { tellSize() }
    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    // The guest may not read the Mac's clipboard.
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        if let url = URL(string: link), ["http", "https"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
    }
    func bell(source: TerminalView) { NSSound.beep() }
    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// Shows a console's terminal, with a margin in its background color.
struct ConsoleView: NSViewRepresentable {
    let console: Console
    let fontSize: Double
    let booted: Bool

    final class Container: NSView {
        var terminal: NSView?
        override func layout() {
            super.layout()
            let frame = bounds.insetBy(dx: 10, dy: 8)
            if let terminal, terminal.frame != frame, frame.width > 50, frame.height > 50 { terminal.frame = frame }
        }
    }

    func makeNSView(context: Context) -> Container {
        let v = Container()
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ container: Container, context: Context) {
        let t = console.view
        container.layer?.backgroundColor = t.nativeBackgroundColor.cgColor
        if t.superview !== container {
            container.terminal?.removeFromSuperview()
            container.terminal = t
            container.addSubview(t)
            container.needsLayout = true
            DispatchQueue.main.async { t.window?.makeFirstResponder(t) }
        }
        if t.font.pointSize != fontSize { t.font = .monospacedSystemFont(ofSize: fontSize, weight: .regular) }
        if booted { console.tellSize() }
    }
}
