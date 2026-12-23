import Foundation
import VmtrHost

/// `vm-tr ui`: a page on 127.0.0.1 that shows the .vmtr files of one folder and what runs in them.
/// The API runs commands in VMs, so every call needs the token printed at startup.
final class VmtrUI {
    private struct Request {
        let method: String
        let path: [String]
        let headers: [String: String]
        let body: Data
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:] }
    }
    private struct Failure: Error { let status: Int; let message: String }

    private let host: VMHost
    private let dir: String
    private let port: UInt16
    private let token = (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    private var signalSources: [DispatchSourceSignal] = []

    init(selfExe: String, dir: String, port: UInt16) {
        self.host = VMHost(exe: selfExe)
        self.dir = dir
        self.port = port
    }

    func run(openBrowser: Bool) -> Never {
        VMHost.exportAssets()
        guard host.open(dir) else { die("cannot open folder \(dir)") }
        signal(SIGPIPE, SIG_IGN)

        let lfd = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1
        setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(lfd, F_SETFD, FD_CLOEXEC)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(lfd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, listen(lfd, 64) == 0 else {
            die("could not bind 127.0.0.1:\(port) (try another --port)")
        }

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            src.setEventHandler { self.shutdown() }
            src.resume()
            signalSources.append(src)
        }

        // After '#', which browsers do not send: the token stays out of requests' URLs.
        let url = "http://127.0.0.1:\(port)/#\(token)"
        print("vm-tr ui: \(host.dir)\n\n  \(url)\n\nCtrl-C stops the UI and the VMs started from it.")
        fflush(stdout)
        if openBrowser {
            _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/open"), arguments: [url])
        }
        Thread.detachNewThread {
            while true {
                let fd = accept(lfd, nil, nil)
                if fd < 0 {
                    if errno != EINTR { usleep(50_000) }
                    continue
                }
                Thread.detachNewThread { self.serve(fd) }
            }
        }
        dispatchMain()
    }

    private func shutdown() {
        let running = host.liveSessions.count
        if running > 0 { print("\nvm-tr ui: stopping \(running) VM(s)...") }
        host.stopAll(timeout: 8)
        exit(0)
    }

    // MARK: HTTP

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let req = readRequest(fd) else { return }
        do {
            // A web page that points its own host name at 127.0.0.1 is still sent that name.
            guard let name = req.headers["host"], ["127.0.0.1:\(port)", "localhost:\(port)"].contains(name) else {
                throw Failure(status: 403, message: "unexpected Host header")
            }
            if req.method == "GET" && req.path.isEmpty {
                respond(fd, 200, "text/html; charset=utf-8", Data(PackageResources.index_html))
                return
            }
            guard req.path.first == "api" else { throw Failure(status: 404, message: "not found") }
            guard req.headers["x-vmtr-token"] == token else {
                throw Failure(status: 401, message: "Open the link that vm-tr ui printed: it carries this session's token.")
            }
            if let result = try route(fd, req) {
                respond(fd, 200, "application/json", try JSONSerialization.data(withJSONObject: result))
            }
        } catch {
            var status = (error as? Failure)?.status ?? 500
            if let e = error as? VMError {
                switch e.kind {
                case .invalid: status = 400
                case .missing: status = 404
                case .conflict: status = 409
                case .failed: status = 500
                }
            }
            let message = (error as? Failure)?.message ?? error.localizedDescription
            respond(fd, status, "application/json", (try? JSONSerialization.data(withJSONObject: ["error": message])) ?? Data())
        }
    }

    private func readRequest(_ fd: Int32) -> Request? {
        var data = Data()
        var tmp = [UInt8](repeating: 0, count: 16384)
        let end = Data("\r\n\r\n".utf8)
        var headEnd: Range<Data.Index>?
        while headEnd == nil {
            let n = read(fd, &tmp, tmp.count)
            guard n > 0, data.count < 65536 else { return nil }
            data.append(tmp, count: n)
            headEnd = data.range(of: end)
        }
        guard let split = headEnd, let head = String(data: data[..<split.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ").map(String.init)
        guard first.count == 3 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length <= 1 << 20 else { return nil }
        var body = Data(data[split.upperBound...])
        while body.count < length {
            let n = read(fd, &tmp, tmp.count)
            guard n > 0 else { return nil }
            body.append(tmp, count: n)
        }
        let path = first[1].split(separator: "?")[0].split(separator: "/").map { $0.removingPercentEncoding ?? "" }
        return Request(method: first[0], path: path, headers: headers, body: body)
    }

    private func respond(_ fd: Int32, _ status: Int, _ type: String, _ body: Data?, extra: String = "") {
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: \(type)\r\n"
            + (body.map { "Content-Length: \($0.count)\r\n" } ?? "")
            + "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n"
            + "Referrer-Policy: no-referrer\r\n"
            + "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; "
            + "connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'\r\n"
            + extra + "\r\n"
        _ = writeAll(fd, Data(head.utf8) + (body ?? Data()))
    }

    // MARK: API

    /// The JSON answer, or nil when the response is already written.
    private func route(_ fd: Int32, _ req: Request) throws -> Any? {
        let p = req.path
        let j = req.json
        let done: [String: Any] = [:]
        if req.method == "GET" && p == ["api", "vms"] { return listVMs() }
        if req.method == "POST" && p == ["api", "vms"] {
            try host.create(j["name"] as? String ?? "", image: j["image"] as? String ?? "")
            return done
        }
        guard p.count == 4, p[1] == "vms" else { throw Failure(status: 404, message: "not found") }
        let name = try host.existing(p[2])
        switch (req.method, p[3]) {
        case ("GET", "console"):
            try streamConsole(fd, name)
            return nil
        case ("GET", "usage"):
            return try JSONSerialization.jsonObject(with: JSONEncoder().encode(try host.usage(name)))
        case ("POST", "input"):
            guard let s = host.session(name), s.send(req.body) else {
                throw Failure(status: 409, message: "\(name) has no console here")
            }
        case ("POST", "size"):
            guard let rows = j["rows"] as? Int, let cols = j["cols"] as? Int else {
                throw Failure(status: 400, message: "rows and cols are missing")
            }
            try host.setTerminalSize(name, rows: rows, cols: cols)
        case ("POST", "exec"):
            let r = try host.exec(name, j["command"] as? String ?? "")
            return ["code": r.code, "output": r.output]
        case ("POST", "start"):
            try host.start(name, cpus: j["cpus"] as? Int ?? 2, memoryMB: j["memory"] as? Int ?? 1024)
        case ("POST", "stop"):
            try host.stop(name)
        case ("POST", "delete"):
            try host.delete(name)
        case ("POST", "mark"):
            try host.mark(name, as: j["name"] as? String ?? "")
        case ("POST", "branch"):
            try host.branch(name, to: j["to"] as? String ?? "", gen: try generation(j))
        case ("POST", "set-head"):
            try host.rewind(name, to: try generation(j))
        default:
            throw Failure(status: 404, message: "not found")
        }
        return done
    }

    private func generation(_ j: [String: Any]) throws -> Int {
        guard let gen = j["gen"] as? Int, gen > 0 else { throw Failure(status: 400, message: "gen is missing") }
        return gen
    }

    private func streamConsole(_ fd: Int32, _ name: String) throws {
        guard let s = host.session(name) else { throw Failure(status: 409, message: "\(name) has no console here") }
        let (past, end) = s.snapshot()
        // The page must not answer terminal queries that are part of the replay.
        respond(fd, 200, "application/octet-stream", nil, extra: "X-Replay-Bytes: \(past.count)\r\n")
        guard writeAll(fd, past) else { return }
        var position = end
        while let (chunk, now) = s.next(after: position, wait: 10) {
            // Terminals ignore NUL; writing one finds out whether the page is still there.
            guard writeAll(fd, chunk.isEmpty ? Data([0]) : chunk) else { return }
            position = now
        }
    }

    private func listVMs() -> Any {
        [
            "dir": host.dir,
            "version": vmtrVersion,
            "canBoot": VMHost.canBoot,
            "hasAlpine": VMHost.hasAlpine,
            "vms": host.list().map(json),
        ] as [String: Any]
    }

    private func json(_ info: VMInfo) -> [String: Any] {
        var vm: [String: Any] = [
            "name": info.name,
            "state": info.state.rawValue,
            // A console from an earlier run says nothing about a VM that was since started elsewhere.
            "consoleLive": info.session?.isAlive ?? false,
            "diskBytes": info.diskBytes,
            "roots": info.roots.map {
                ["gen": $0.gen, "time": $0.time.timeIntervalSince1970 * 1000, "bytes": $0.bytes,
                 "head": $0.isHead, "ram": $0.hasRAM, "mark": $0.mark] as [String: Any]
            },
        ]
        vm["pid"] = info.pid
        vm["console"] = info.session?.id
        vm["bootMs"] = info.session?.bootMs
        vm["error"] = info.error
        return vm
    }
}
