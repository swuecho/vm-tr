import SwiftUI
import VmtrHost

/// A small form that stays open, showing why, when its action fails.
struct FormSheet<Fields: View>: View {
    let title: String
    let text: String
    let action: String
    let working: String
    let valid: Bool
    let run: (_ done: @escaping (String?) -> Void) -> Void
    @ViewBuilder let fields: Fields
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form { fields }.disabled(busy)
            if let failure { Text(failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small); Text(working).foregroundStyle(.secondary) }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Button(action) {
                    busy = true
                    failure = nil
                    run { busy = false; failure = $0; if $0 == nil { dismiss() } }
                }
                .keyboardShortcut(.defaultAction).disabled(busy || !valid)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}

struct NewVMSheet: View {
    @ObservedObject var model: AppModel
    @State private var name = ""
    @State private var from = "alpine:3.21"
    @State private var image = ""

    private static let images = [("alpine:3.21", "Alpine 3.21, installs packages with apk"), ("python:3.12-alpine", "Python 3.12"),
                                 ("node:22-alpine", "Node.js 22"), ("ubuntu:24.04", "Ubuntu 24.04"), ("other", "Another container image")]

    var body: some View {
        FormSheet(
            title: "New VM",
            text: from.isEmpty ? "Ready at once and works offline. It has no Python, Node or package manager."
                : "Downloads the image from its registry (Docker Hub unless the name says otherwise). This can take a minute.",
            action: "Create", working: "Creating…", valid: !name.isEmpty && (from != "other" || !image.isEmpty),
            run: { done in
                let file = name.vmFile, source = from == "other" ? image : from
                model.run(select: file, { try $0.create(file, image: source) }, done: done)
            }
        ) {
            TextField("Name", text: $name)
            Picker("Start from", selection: $from) {
                ForEach(Self.images, id: \.0) { Text($0.1).tag($0.0) }
                if VMHost.hasAlpine { Text("Minimal Linux, basic commands only").tag("") }
            }
            if from == "other" { TextField("Image", text: $image, prompt: Text("ghcr.io/owner/name:tag")) }
        }
        .onAppear { name = model.unusedName("vm") }
    }
}

struct SnapshotSheet: View {
    @ObservedObject var model: AppModel
    let vm: VMInfo
    @State private var name = ""

    var body: some View {
        FormSheet(title: "Take a snapshot of \(vm.name.vmTitle)", text: "Keeps the disk as it is now, so you can branch from it or rewind to it.",
                  action: "Take Snapshot", working: "Saving…", valid: !name.isEmpty,
                  run: { done in model.run({ try $0.mark(vm.name, as: name) }, done: done) }) {
            TextField("Name", text: $name, prompt: Text("before-upgrade"))
        }
    }
}

struct BranchSheet: View {
    @ObservedObject var model: AppModel
    let vm: VMInfo
    let root: VMRoot
    @State private var name = ""

    var body: some View {
        FormSheet(title: "Branch from \(root.title)", text: "Makes a new VM from this snapshot. It takes almost no disk space until the two differ.",
                  action: "Create Branch", working: "Creating…", valid: !name.isEmpty,
                  run: { done in
                      let file = name.vmFile
                      model.run(select: file, { try $0.branch(vm.name, to: file, gen: root.gen) }, done: done)
                  }) {
            TextField("New VM's name", text: $name)
        }
        .onAppear { name = model.unusedName(vm.name.vmTitle) }
    }
}
