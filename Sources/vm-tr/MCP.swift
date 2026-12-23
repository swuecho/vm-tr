import Foundation
import VmtrHost
import CVMtr

/// Built-in stdio JSON-RPC 2.0 Model Context Protocol (MCP) server for `vm-tr`.
/// Run via `vm-tr mcp` and configure in any MCP client (Antigravity, Claude Desktop, Cursor, etc.).
enum VmtrMCP {
    static func run(selfExe: String) -> Never {
        // Line-buffered stdout for stdio JSON-RPC framing.
        setbuf(stdout, nil)

        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                sendError(id: nil, code: -32700, message: "Parse error")
                continue
            }

            let id = obj["id"]
            guard let method = obj["method"] as? String else {
                if id != nil { sendError(id: id, code: -32600, message: "Invalid Request") }
                continue
            }
            let params = obj["params"] as? [String: Any] ?? [:]

            switch method {
            case "initialize":
                let clientProto = params["protocolVersion"] as? String ?? "2024-11-05"
                sendResult(id: id, result: [
                    "protocolVersion": clientProto,
                    "capabilities": [
                        "tools": [:] as [String: Any]
                    ],
                    "serverInfo": [
                        "name": "vm-tr",
                        "version": vmtrVersion
                    ]
                ])

            case "notifications/initialized":
                break // notification, no response

            case "ping":
                sendResult(id: id, result: [:] as [String: Any])

            case "tools/list":
                sendResult(id: id, result: ["tools": toolDefinitions()])

            case "tools/call":
                guard let name = params["name"] as? String else {
                    sendError(id: id, code: -32602, message: "Missing tool name")
                    continue
                }
                let args = params["arguments"] as? [String: Any] ?? [:]
                let (text, isError) = callTool(name: name, args: args, selfExe: selfExe)
                sendResult(id: id, result: [
                    "content": [["type": "text", "text": text]],
                    "isError": isError
                ])

            default:
                if id != nil {
                    sendError(id: id, code: -32601, message: "Method not found: \(method)")
                }
            }
        }
        exit(0)
    }

    private static func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              var str = String(data: data, encoding: .utf8) else { return }
        str.append("\n")
        fputs(str, stdout)
        fflush(stdout)
    }

    private static func sendResult(id: Any?, result: Any) {
        var resp: [String: Any] = ["jsonrpc": "2.0", "result": result]
        if let id = id { resp["id"] = id } else { resp["id"] = NSNull() }
        sendJSON(resp)
    }

    private static func sendError(id: Any?, code: Int, message: String) {
        var resp: [String: Any] = [
            "jsonrpc": "2.0",
            "error": ["code": code, "message": message]
        ]
        if let id = id { resp["id"] = id } else { resp["id"] = NSNull() }
        sendJSON(resp)
    }

    private static func toolDefinitions() -> [[String: Any]] {
        return [
            [
                "name": "vm_init",
                "description": "Create a new single-file CoW Linux VM (.vmtr). Defaults to cloning the bundled bootable Alpine Linux template (zero Docker, ~1ms CoW clone).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Destination .vmtr file path"],
                        "alpine": ["type": "boolean", "description": "Clone bundled bootable Alpine Linux template (default: true)"],
                        "size": ["type": "string", "description": "Empty sparse disk size when alpine=false (e.g. '512M', '4G')"]
                    ],
                    "required": ["file"]
                ]
            ],
            [
                "name": "vm_pull",
                "description": "Pull a linux/arm64 OCI image directly from Docker Hub / GHCR (zero Docker) into a bootable single-file CoW .vmtr Linux VM with outbound networking.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "image": ["type": "string", "description": "OCI image ref (e.g. 'python:3.12-alpine', 'node:22-alpine', 'alpine:3.21')"],
                        "file": ["type": "string", "description": "Optional output .vmtr path"],
                        "size": ["type": "string", "description": "Virtual ext4 disk size (default: '2G', sparse on disk)"]
                    ],
                    "required": ["image"]
                ]
            ],
            [
                "name": "vm_start",
                "description": "Boot a .vmtr Linux VM headless in the background (~0.3s) and wait until its in-guest vsock agent is ready for vm_exec.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to .vmtr file"],
                        "cpus": ["type": "integer", "description": "vCPU count (default: 2)"],
                        "memory_mb": ["type": "integer", "description": "Memory in MB (default: 512)"],
                        "ports": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional HOST:GUEST port forwards (e.g. ['5433:5432'])"
                        ],
                        "mounts": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional VirtioFS host directory mounts (HOST_DIR:GUEST_PATH[:ro], e.g. ['/path/to/repo:/work:ro'])"
                        ]
                    ],
                    "required": ["file"]
                ]
            ],
            [
                "name": "vm_exec",
                "description": "Execute a shell command inside a running .vmtr Linux VM over vsock (zero SSH). Returns exit code and combined stdout/stderr.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to running .vmtr file"],
                        "command": ["type": "string", "description": "Shell command to run via /bin/sh -c inside the guest"]
                    ],
                    "required": ["file", "command"]
                ]
            ],
            [
                "name": "vm_cp",
                "description": "Copy a file between the macOS host and a running .vmtr Linux VM over vsock (zero SSH).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to running .vmtr file"],
                        "direction": ["type": "string", "enum": ["to_guest", "from_guest"], "description": "'to_guest' copies host_path -> guest_path; 'from_guest' copies guest_path -> host_path"],
                        "host_path": ["type": "string", "description": "File path on macOS host"],
                        "guest_path": ["type": "string", "description": "File path inside Linux guest"]
                    ],
                    "required": ["file", "direction", "host_path", "guest_path"]
                ]
            ],
            [
                "name": "vm_mark",
                "description": "Commit an immutable named CoW snapshot root (works live while VM is running, or offline).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to .vmtr file"],
                        "name": ["type": "string", "description": "Snapshot mark name (e.g. 'before-refactor')"],
                        "with_ram": ["type": "boolean", "description": "Also capture VM RAM state (live VMs only, default: false)"]
                    ],
                    "required": ["file", "name"]
                ]
            ],
            [
                "name": "vm_branch",
                "description": "Instantly CoW-clone a .vmtr VM to a new file (~1ms via APFS clonefile), optionally setting head to a specific generation or mark.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "src": ["type": "string", "description": "Source .vmtr file"],
                        "dst": ["type": "string", "description": "Destination .vmtr file (must not exist)"],
                        "ref": ["type": "string", "description": "Optional generation number or mark name to start the branch at"]
                    ],
                    "required": ["src", "dst"]
                ]
            ],
            [
                "name": "vm_set_head",
                "description": "Rewind a stopped .vmtr VM to an earlier generation or mark (newer roots stay in the file).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to stopped .vmtr file"],
                        "ref": ["type": "string", "description": "Target generation number or mark name"]
                    ],
                    "required": ["file", "ref"]
                ]
            ],
            [
                "name": "vm_roots",
                "description": "List all immutable snapshot roots, marks, timestamps, and live page counts in a .vmtr file (safe while VM is running).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to .vmtr file"]
                    ],
                    "required": ["file"]
                ]
            ],
            [
                "name": "vm_status",
                "description": "Show running/stopped state (and PID), head root/mark, root count, and on-disk vs. apparent size of a .vmtr file.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to .vmtr file"]
                    ],
                    "required": ["file"]
                ]
            ],
            [
                "name": "vm_stop",
                "description": "Gracefully shut down a running .vmtr VM and commit a final CoW root.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "file": ["type": "string", "description": "Path to running .vmtr file"]
                    ],
                    "required": ["file"]
                ]
            ]
        ]
    }

    private static func runSubcommand(_ selfExe: String, _ args: [String]) -> (Int32, String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: selfExe)
        proc.arguments = args
        let pipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            return (1, "failed to launch vm-tr: \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        return (proc.terminationStatus, out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func callTool(name: String, args: [String: Any], selfExe: String) -> (String, Bool) {
        switch name {
        case "vm_init":
            guard let file = args["file"] as? String else { return ("missing 'file'", true) }
            let alpine = (args["alpine"] as? Bool) ?? (args["size"] == nil)
            var cliArgs = ["init", file]
            if alpine {
                cliArgs.append("--alpine")
            } else if let sz = args["size"] as? String {
                cliArgs += ["--size", sz]
            }
            let (rc, out) = runSubcommand(selfExe, cliArgs)
            return (out, rc != 0)

        case "vm_pull":
            guard let image = args["image"] as? String else { return ("missing 'image'", true) }
            var cliArgs = ["pull", image]
            if let file = args["file"] as? String, !file.isEmpty { cliArgs.append(file) }
            if let sz = args["size"] as? String, !sz.isEmpty { cliArgs += ["--size", sz] }
            let (rc, out) = runSubcommand(selfExe, cliArgs)
            return (out, rc != 0)

        case "vm_start":
            guard let file = args["file"] as? String else { return ("missing 'file'", true) }
            if let reply = sendControl(file, command: "PING"), reply.hasPrefix("OK") {
                return ("\(file) is already running (\(reply.trimmingCharacters(in: .whitespacesAndNewlines)))", false)
            }
            let cpus = (args["cpus"] as? Int) ?? 2
            let mem = (args["memory_mb"] as? Int) ?? 512
            let ports = (args["ports"] as? [String]) ?? []
            let mounts = (args["mounts"] as? [String]) ?? []

            var cliArgs = ["run", file, "--headless", "--cpus", "\(cpus)", "--memory", "\(mem)"]
            for p in ports { cliArgs += ["--port", p] }
            for m in mounts { cliArgs += ["--mount", m] }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: selfExe)
            proc.arguments = cliArgs
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                return ("failed to start VM: \(error.localizedDescription)", true)
            }

            // Wait for vmtr-agent + switched rootfs readiness (~0.3-0.5s)
            for _ in 0..<200 {
                if !proc.isRunning {
                    return ("VM exited unexpectedly during boot (status \(proc.terminationStatus))", true)
                }
                if let (rc, _) = execControl(file, command: "test -f /etc/hostname", streamToStdout: false), rc == 0 {
                    return ("started \(file) (pid=\(proc.processIdentifier), ready for vm_exec)", false)
                }
                usleep(50_000)
            }
            return ("timed out waiting for \(file) guest agent readiness", true)

        case "vm_exec":
            guard let file = args["file"] as? String,
                  let command = args["command"] as? String else {
                return ("missing 'file' or 'command'", true)
            }
            guard let (code, data) = execControl(file, command: command, streamToStdout: false) else {
                return ("\(file) is not running (or agent unavailable)", true)
            }
            let output = String(data: data, encoding: .utf8) ?? ""
            let summary = "exit_code: \(code)\n\(output)"
            return (summary.trimmingCharacters(in: .whitespacesAndNewlines), code != 0)

        case "vm_cp":
            guard let file = args["file"] as? String,
                  let dir = args["direction"] as? String,
                  let hostPath = args["host_path"] as? String,
                  let guestPath = args["guest_path"] as? String else {
                return ("missing 'file', 'direction', 'host_path', or 'guest_path'", true)
            }
            let cliArgs: [String]
            if dir == "to_guest" {
                cliArgs = ["cp", hostPath, "\(file):\(guestPath)"]
            } else if dir == "from_guest" {
                cliArgs = ["cp", "\(file):\(guestPath)", hostPath]
            } else {
                return ("invalid direction '\(dir)' (expected 'to_guest' or 'from_guest')", true)
            }
            let (rc, out) = runSubcommand(selfExe, cliArgs)
            return (out, rc != 0)

        case "vm_mark":
            guard let file = args["file"] as? String,
                  let markName = args["name"] as? String else {
                return ("missing 'file' or 'name'", true)
            }
            var cliArgs = ["mark", file, markName]
            if (args["with_ram"] as? Bool) == true { cliArgs.append("--with-ram") }
            let (rc, out) = runSubcommand(selfExe, cliArgs)
            return (out, rc != 0)

        case "vm_branch":
            guard let src = args["src"] as? String,
                  let dst = args["dst"] as? String else {
                return ("missing 'src' or 'dst'", true)
            }
            var cliArgs = ["branch", src, dst]
            if let ref = args["ref"] as? String, !ref.isEmpty { cliArgs.append(ref) }
            let (rc, out) = runSubcommand(selfExe, cliArgs)
            return (out, rc != 0)

        case "vm_set_head":
            guard let file = args["file"] as? String,
                  let ref = args["ref"] as? String else {
                return ("missing 'file' or 'ref'", true)
            }
            let (rc, out) = runSubcommand(selfExe, ["set-head", file, ref])
            return (out, rc != 0)

        case "vm_roots":
            guard let file = args["file"] as? String else { return ("missing 'file'", true) }
            let (rc, out) = runSubcommand(selfExe, ["roots", file])
            return (out, rc != 0)

        case "vm_status":
            guard let file = args["file"] as? String else { return ("missing 'file'", true) }
            let (rc, out) = runSubcommand(selfExe, ["status", file])
            return (out, rc != 0)

        case "vm_stop":
            guard let file = args["file"] as? String else { return ("missing 'file'", true) }
            let (rc, out) = runSubcommand(selfExe, ["stop", file])
            if rc != 0 { return (out, true) }
            // Wait briefly for .ctl removal so subsequent set-head/branch sees clean committed state
            let ctl = file + ".ctl"
            for _ in 0..<100 {
                if !FileManager.default.fileExists(atPath: ctl) { break }
                usleep(50_000)
            }
            return (out.isEmpty ? "stopped \(file)" : out, false)

        default:
            return ("unknown tool: \(name)", true)
        }
    }
}
