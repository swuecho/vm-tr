import CryptoKit
import Foundation
import VmtrHost
import CVMtr

/// Pure-Swift OCI v2 image puller (`vm-tr pull IMAGE [OUT.vmtr] [--size SIZE]`).
/// Fetches linux/arm64 layers directly from Docker Hub / GHCR / any OCI registry,
/// then formats & extracts them into a single `.vmtr` ext4 CoW file using vm-tr's
/// own Linux 6.12 kernel + VirtioFS (zero Docker, zero Homebrew e2fsprogs, 100%
/// faithful Linux permissions, UIDs/GIDs, symlinks, and case-sensitivity).
enum VmtrOCI {
    struct ImageRef {
        let registry: String
        let repository: String
        let reference: String
        let displayName: String
    }

    static func parseRef(_ raw: String) -> ImageRef {
        var s = raw
        var ref = "latest"
        if let atIdx = s.firstIndex(of: "@") {
            ref = String(s[s.index(after: atIdx)...])
            s = String(s[..<atIdx])
        }
        // With both a tag and a digest, the digest counts.
        if let colonIdx = s.lastIndex(of: ":"), !s[colonIdx...].contains("/") {
            if ref == "latest" { ref = String(s[s.index(after: colonIdx)...]) }
            s = String(s[..<colonIdx])
        }
        let parts = s.split(separator: "/").map(String.init)
        let registry: String
        let repo: String
        if parts.count == 1 {
            registry = "registry-1.docker.io"
            repo = "library/\(parts[0])"
        } else if parts[0].contains(".") || parts[0].contains(":") || parts[0] == "localhost" {
            registry = parts[0] == "docker.io" ? "registry-1.docker.io" : parts[0]
            repo = parts.dropFirst().joined(separator: "/")
        } else {
            registry = "registry-1.docker.io"
            repo = parts.joined(separator: "/")
        }
        return ImageRef(registry: registry, repository: repo, reference: ref, displayName: raw)
    }

    static func defaultOutPath(_ ref: ImageRef) -> String {
        let base = ref.repository.split(separator: "/").last.map(String.init) ?? "image"
        let tag = ref.reference.replacingOccurrences(of: ":", with: "-")
        let clean = "\(base)-\(tag)".map { ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_") ? $0 : "-" }
        return String(clean) + ".vmtr"
    }

    private static func failure(_ message: String, code: Int = 1) -> NSError {
        NSError(domain: "vm-tr", code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func makeURL(_ s: String) throws -> URL {
        guard let url = URL(string: s) else { throw failure("not a valid registry address: \(s)") }
        return url
    }

    /// What a registry sends must be what its digest names.
    private static func check(_ hash: SHA256.Digest, against digest: String, _ what: String) throws {
        guard digest.hasPrefix("sha256:") else { throw failure("\(what): unsupported digest \(digest)") }
        let actual = "sha256:" + hash.map { String(format: "%02x", $0) }.joined()
        guard actual == digest else { throw failure("\(what) is damaged: its checksum is \(actual), expected \(digest)") }
    }

    private static func sha256(of file: URL) throws -> SHA256.Digest {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try handle.read(upToCount: 1 << 20) }), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        return hash.finalize()
    }

    /// The guest's tar knows gzip and plain archives; macOS has no zstd of its own.
    private static func unpackZstd(_ file: URL) throws {
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
            + ["/opt/homebrew/bin", "/usr/local/bin"]
        guard let tool = folders.map({ $0 + "/zstd" }).first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw failure("this image has zstd-compressed layers: install zstd first (brew install zstd)")
        }
        let packed = file.appendingPathExtension("zst")
        try FileManager.default.moveItem(at: file, to: packed)
        let proc = try Process.run(URL(fileURLWithPath: tool), arguments: ["-d", "-q", "--rm", packed.path, "-o", file.path])
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw failure("zstd could not unpack a layer") }
    }

    private static func syncRequest(_ req: URLRequest) throws -> (Data, HTTPURLResponse) {
        let sem = DispatchSemaphore(value: 0)
        var outData: Data?
        var outResp: URLResponse?
        var outErr: Error?
        let task = URLSession.shared.dataTask(with: req) { d, r, e in
            outData = d; outResp = r; outErr = e
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let err = outErr { throw err }
        guard let http = outResp as? HTTPURLResponse, let data = outData else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid HTTP response"])
        }
        return (data, http)
    }

    private static func downloadToFile(_ req: URLRequest, dest: URL) throws -> HTTPURLResponse {
        let sem = DispatchSemaphore(value: 0)
        var outResp: URLResponse?
        var outErr: Error?
        let task = URLSession.shared.downloadTask(with: req) { tmpURL, r, e in
            outResp = r
            if let e = e {
                outErr = e
            } else if let tmpURL = tmpURL {
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.moveItem(at: tmpURL, to: dest)
                } catch {
                    outErr = error
                }
            }
            sem.signal()
        }
        task.resume()
        sem.wait()
        if let err = outErr { throw err }
        guard let http = outResp as? HTTPURLResponse else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid HTTP response"])
        }
        return http
    }

    private static func fetchBearerToken(from wwwAuth: String) throws -> String {
        func extract(_ key: String) -> String? {
            guard let range = wwwAuth.range(of: "\(key)=\"") else { return nil }
            let rest = wwwAuth[range.upperBound...]
            guard let end = rest.firstIndex(of: "\"") else { return nil }
            return String(rest[..<end])
        }
        guard let realm = extract("realm") else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "unsupported WWW-Authenticate: \(wwwAuth)"])
        }
        guard var comps = URLComponents(string: realm) else { throw failure("unsupported WWW-Authenticate: \(wwwAuth)") }
        var items: [URLQueryItem] = comps.queryItems ?? []
        if let svc = extract("service") { items.append(URLQueryItem(name: "service", value: svc)) }
        if let scope = extract("scope") { items.append(URLQueryItem(name: "scope", value: scope)) }
        comps.queryItems = items
        guard let url = comps.url else { throw failure("unsupported WWW-Authenticate: \(wwwAuth)") }
        let req = URLRequest(url: url)
        let (data, http) = try syncRequest(req)
        guard http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (json["token"] as? String) ?? (json["access_token"] as? String) else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "failed to obtain OCI bearer token (HTTP \(http.statusCode))"])
        }
        return token
    }

    private static func registryJSON(url: URL, accept: String, digest: String?, token: inout String?) throws -> [String: Any] {
        for attempt in 0..<2 {
            var req = URLRequest(url: url)
            req.setValue(accept, forHTTPHeaderField: "Accept")
            if let tok = token { req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization") }
            let (data, http) = try syncRequest(req)
            if http.statusCode == 401, attempt == 0,
               let www = http.value(forHTTPHeaderField: "WWW-Authenticate") {
                token = try fetchBearerToken(from: www)
                continue
            }
            guard http.statusCode == 200 else {
                let body = String(data: data.prefix(200), encoding: .utf8) ?? ""
                throw NSError(domain: "vm-tr", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "registry HTTP \(http.statusCode) for \(url.path): \(body)"
                ])
            }
            if let digest = digest { try check(SHA256.hash(data: data), against: digest, "the image's description") }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "invalid JSON from registry"])
            }
            return json
        }
        throw NSError(domain: "vm-tr", code: 401, userInfo: [NSLocalizedDescriptionKey: "registry authentication failed"])
    }

    static func pull(
        image: String,
        outFile: String?,
        sizeStr: String,
        kernelOpt: String?,
        initrdOpt: String?,
        selfExe: String
    ) throws {
        let ref = parseRef(image)
        let dst = outFile ?? defaultOutPath(ref)
        if FileManager.default.fileExists(atPath: dst) {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(dst): already exists"])
        }
        let diskBytes = parseSize(sizeStr)

        let manifestAccept = [
            "application/vnd.oci.image.index.v1+json",
            "application/vnd.docker.distribution.manifest.list.v2+json",
            "application/vnd.oci.image.manifest.v1+json",
            "application/vnd.docker.distribution.manifest.v2+json"
        ].joined(separator: ", ")

        let scheme = (ref.registry.hasPrefix("localhost") || ref.registry.hasPrefix("127.0.0.1")) ? "http" : "https"
        let baseURL = "\(scheme)://\(ref.registry)/v2/\(ref.repository)"
        var token: String? = nil

        print("pulling \(ref.displayName) (linux/arm64)...")
        var manifest = try registryJSON(
            url: makeURL("\(baseURL)/manifests/\(ref.reference)"),
            accept: manifestAccept,
            digest: ref.reference.contains(":") ? ref.reference : nil,
            token: &token
        )

        // Resolve multi-arch manifest list / OCI index -> linux/arm64
        if let manifests = manifest["manifests"] as? [[String: Any]] {
            let pick = manifests.first(where: { m in
                guard let p = m["platform"] as? [String: Any] else { return false }
                return (p["os"] as? String) == "linux" && (p["architecture"] as? String) == "arm64"
            })
            guard let chosen = pick, let digest = chosen["digest"] as? String else {
                throw NSError(domain: "vm-tr", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "no linux/arm64 manifest found for \(ref.displayName)"
                ])
            }
            manifest = try registryJSON(
                url: makeURL("\(baseURL)/manifests/\(digest)"),
                accept: manifestAccept,
                digest: digest,
                token: &token
            )
        }

        guard let layers = manifest["layers"] as? [[String: Any]], !layers.isEmpty else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "manifest has no layers"])
        }

        // Fetch image config (for Env / WorkingDir)
        var imageEnv: [String] = []
        if let cfgObj = manifest["config"] as? [String: Any], let cfgDigest = cfgObj["digest"] as? String {
            let cfgJSON = try registryJSON(
                url: makeURL("\(baseURL)/blobs/\(cfgDigest)"),
                accept: "application/vnd.oci.image.config.v1+json, application/vnd.docker.container.image.v1+json",
                digest: cfgDigest,
                token: &token
            )
            if let cfgInner = cfgJSON["config"] as? [String: Any],
               let envs = cfgInner["Env"] as? [String] {
                imageEnv = envs
            }
        }

        var template = Array((NSTemporaryDirectory() + "vmtr-pull.XXXXXX").utf8CString)
        guard mkdtemp(&template) != nil else { throw failure("cannot make a temporary folder: \(String(cString: strerror(errno)))") }
        let tmpDir = String(cString: template)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        var layerFiles: [(String, Bool)] = []
        for (idx, layer) in layers.enumerated() {
            let what = "layer \(idx + 1)/\(layers.count)"
            guard let digest = layer["digest"] as? String else { throw failure("\(what) has no digest") }
            let fname = String(format: "layer-%03d", idx)
            let destURL = URL(fileURLWithPath: "\(tmpDir)/\(fname)")

            var status = 0
            for attempt in 0..<2 {
                var req = URLRequest(url: try makeURL("\(baseURL)/blobs/\(digest)"))
                if let tok = token { req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization") }
                let http = try downloadToFile(req, dest: destURL)
                status = http.statusCode
                // A token can expire during a long pull.
                guard status == 401, attempt == 0, let www = http.value(forHTTPHeaderField: "WWW-Authenticate") else { break }
                token = try fetchBearerToken(from: www)
            }
            guard status == 200 else { throw failure("failed downloading \(what) (HTTP \(status))", code: status) }
            try check(sha256(of: destURL), against: digest, what)
            let sz = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? UInt64) ?? 0
            print("  \(what): \(fmtBytes(sz))")

            // By content: media types are not always right.
            let handle = try FileHandle(forReadingFrom: destURL)
            let magic = [UInt8](try handle.read(upToCount: 4) ?? Data())
            try handle.close()
            if magic == [0x28, 0xb5, 0x2f, 0xfd] { try unpackZstd(destURL) }
            layerFiles.append((fname, magic.starts(with: [0x1f, 0x8b])))
        }

        // Write env exports file for guest /sbin/init
        let envLines = imageEnv.map { line -> String in
            let escaped = line.replacingOccurrences(of: "'", with: "'\\''")
            return "export '\(escaped)'"
        }.joined(separator: "\n")
        try (envLines + "\n").write(toFile: "\(tmpDir)/oci-env.sh", atomically: true, encoding: .utf8)

        // Generate in-guest ext4 format + OCI layer extraction script
        var extractBlock = ""
        for (fname, isGzip) in layerFiles {
            extractBlock += """
            add_layer "/work/\(fname)" \(isGzip ? "z" : "")

            """
        }

        let buildScript = """
        #!/bin/sh
        set -e
        /sbin/mke2fs -q -t ext4 -F -b 4096 -L vmtr-root /dev/nbd0
        mkdir -p /newroot
        mount -t ext4 /dev/nbd0 /newroot

        # add_layer FILE [z]: first what the layer takes away from the layers below it. `.wh.NAME` deletes
        # NAME, `.wh..wh..opq` everything in its directory. These are not files of the image themselves.
        add_layer() {
          tar -t$2f "$1" > /layer.list
          while IFS= read -r entry; do
            path="/newroot/$entry"
            case "/$entry/" in */../*) continue ;; esac
            case "$entry" in
              */.wh..wh..opq|.wh..wh..opq)
                dir="${path%/*}"
                if [ -d "$dir" ]; then find "$dir" -mindepth 1 -maxdepth 1 -exec rm -rf {} +; fi ;;
              */.wh..wh.*|.wh..wh.*) ;;
              */.wh.*|.wh.*)
                name="${path##*/.wh.}"
                case "$name" in ''|.|..) ;; *) rm -rf "${path%/*}/$name" ;; esac ;;
              */)
                path="${path%/}"
                if [ -L "$path" ] || [ ! -d "$path" ]; then rm -f "$path"; fi ;;
              *)
                if [ -d "$path" ] && [ ! -L "$path" ]; then rm -rf "$path"; fi ;;
            esac
          done < /layer.list
          tar -x$2f "$1" -C /newroot
          find /newroot -name '.wh.*' -exec rm -rf {} +
        }
        \(extractBlock)
        mkdir -p /newroot/proc /newroot/sys /newroot/dev /newroot/dev/pts /newroot/tmp /newroot/run /newroot/sbin /newroot/sbin/vmtr /newroot/etc /newroot/root
        chmod 1777 /newroot/tmp
        cp /bin/busybox /newroot/sbin/vmtr/busybox
        cp /work/oci-env.sh /newroot/etc/vmtr-env.sh
        echo "vm-tr" > /newroot/etc/hostname
        rm -f /newroot/sbin/udhcpc.script /newroot/sbin/init
        cat > /newroot/sbin/udhcpc.script << 'DHCP_EOF'
        #!/bin/sh
        BB=/sbin/vmtr/busybox
        case "$1" in
          deconfig)
            $BB ip addr flush dev "$interface" 2>/dev/null || true
            ;;
          bound|renew)
            $BB ip addr flush dev "$interface" 2>/dev/null || true
            $BB ip addr add "$ip/${mask:-24}" dev "$interface"
            if [ -n "$router" ]; then
              for r in $router; do
                $BB ip route replace default via "$r" dev "$interface"
                break
              done
            fi
            if [ -n "$dns" ]; then
              : > /etc/resolv.conf
              for d in $dns; do
                echo "nameserver $d" >> /etc/resolv.conf
              done
            fi
            ;;
        esac
        DHCP_EOF
        chmod +x /newroot/sbin/udhcpc.script

        cat > /newroot/sbin/init << 'INIT_EOF'
        #!/bin/sh
        BB=/sbin/vmtr/busybox
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
        export HOME=/root
        [ -f /etc/vmtr-env.sh ] && . /etc/vmtr-env.sh
        $BB mount -t proc proc /proc 2>/dev/null || true
        $BB mount -t sysfs sysfs /sys 2>/dev/null || true
        $BB mount -t devtmpfs devtmpfs /dev 2>/dev/null || true
        $BB mkdir -p /dev/pts /dev/shm
        $BB mount -t devpts devpts /dev/pts 2>/dev/null || true
        $BB hostname -F /etc/hostname 2>/dev/null || true
        $BB ip link set lo up 2>/dev/null || true
        if [ -d /sys/class/net/eth0 ]; then
          $BB ip link set eth0 up 2>/dev/null || true
          $BB udhcpc -i eth0 -q -n -s /sbin/udhcpc.script >/dev/null 2>&1 &
        fi
        SH=/bin/sh
        [ -x /bin/bash ] && SH=/bin/bash
        while true; do
          # A session of its own that opens the console: without a controlling terminal there is
          # no job control, and Ctrl-C stops nothing.
          if [ -c /dev/hvc0 ]; then
            $BB setsid $BB sh -c 'exec "$0" </dev/hvc0 >/dev/hvc0 2>&1' "$SH"
          else
            $SH
          fi
          $BB sync
          $BB poweroff -f
        done
        INIT_EOF
        chmod +x /newroot/sbin/init

        umount /newroot
        sync
        """
        try buildScript.write(toFile: "\(tmpDir)/build.sh", atomically: true, encoding: .utf8)

        // Create fresh sparse .vmtr disk
        var errBuf = [CChar](repeating: 0, count: 256)
        if vmtr_create(dst, diskBytes, &errBuf, errBuf.count) != 0 { throw failure(String(cString: errBuf)) }
        var ready = false
        defer { if !ready { try? FileManager.default.removeItem(atPath: dst) } }

        print("building ext4 .vmtr inside Linux 6.12 kernel...")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: selfExe)
        var pArgs = [
            "run", dst,
            "--cpus", "2", "--memory", "512",
            "--mount", "\(tmpDir):/work:ro",
            "--cmdline", "console=hvc0 quiet vmtr.build=/work/build.sh"
        ]
        if let k = kernelOpt { pArgs += ["--kernel", k] }
        if let r = initrdOpt { pArgs += ["--initrd", r] }
        proc.arguments = pArgs
        let console = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = console
        proc.standardError = console
        try proc.run()
        let output = String(decoding: console.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()

        // The VM stops the same way whether the script worked or not: only its console tells.
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let end = lines.lastIndex { $0.hasPrefix("[vmtr-build] exit=") }
        guard proc.terminationStatus == 0, let end = end, lines[end] == "[vmtr-build] exit=0" else {
            let isKernel = { (line: String) in line.range(of: "^\\[ *[0-9]+\\.[0-9]+\\]", options: .regularExpression) != nil }
            let reason = lines[..<(end ?? lines.count)].last { !$0.isEmpty && !isKernel($0) } ?? "no output"
            let hint = output.contains("No space left") ? " (the image needs more than --size \(sizeStr))" : ""
            throw failure("building the disk failed: \(reason)\(hint)")
        }

        // Tag the freshly built root with a clean 'pulled' mark
        guard let s = vmtr_open(dst, 0, &errBuf, errBuf.count) else { throw failure(String(cString: errBuf)) }
        var gen: UInt64 = 0
        let rc = vmtr_commit(s, "pulled", nil, 0, &gen, &errBuf, errBuf.count)
        vmtr_close(s)
        guard rc == 0 else { throw failure(String(cString: errBuf)) }
        ready = true

        var st = stat()
        let diskInfo = (stat(dst, &st) == 0) ? fmtBytes(UInt64(st.st_blocks) * 512) : "?"
        print("ready: \(dst) (\(diskInfo) on disk, \(sizeStr) virtual, mark=pulled)")
    }
}
