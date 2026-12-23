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
        } else if let colonIdx = s.lastIndex(of: ":") {
            let after = s[s.index(after: colonIdx)...]
            if !after.contains("/") {
                ref = String(after)
                s = String(s[..<colonIdx])
            }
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
        var comps = URLComponents(string: realm)!
        var items: [URLQueryItem] = comps.queryItems ?? []
        if let svc = extract("service") { items.append(URLQueryItem(name: "service", value: svc)) }
        if let scope = extract("scope") { items.append(URLQueryItem(name: "scope", value: scope)) }
        comps.queryItems = items
        let req = URLRequest(url: comps.url!)
        let (data, http) = try syncRequest(req)
        guard http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (json["token"] as? String) ?? (json["access_token"] as? String) else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "failed to obtain OCI bearer token (HTTP \(http.statusCode))"])
        }
        return token
    }

    private static func registryJSON(url: URL, accept: String, token: inout String?) throws -> [String: Any] {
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
            url: URL(string: "\(baseURL)/manifests/\(ref.reference)")!,
            accept: manifestAccept,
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
                url: URL(string: "\(baseURL)/manifests/\(digest)")!,
                accept: manifestAccept,
                token: &token
            )
        }

        guard let layers = manifest["layers"] as? [[String: Any]], !layers.isEmpty else {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: "manifest has no layers"])
        }

        // Fetch image config (for Env / WorkingDir)
        var imageEnv: [String] = []
        if let cfgObj = manifest["config"] as? [String: Any], let cfgDigest = cfgObj["digest"] as? String {
            if let cfgJSON = try? registryJSON(
                url: URL(string: "\(baseURL)/blobs/\(cfgDigest)")!,
                accept: "application/vnd.oci.image.config.v1+json, application/vnd.docker.container.image.v1+json",
                token: &token
            ), let cfgInner = cfgJSON["config"] as? [String: Any],
               let envs = cfgInner["Env"] as? [String] {
                imageEnv = envs
            }
        }

        let tmpDir = "/tmp/vmtr-pull-\(getpid())"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        var layerFiles: [(String, Bool)] = []
        for (idx, layer) in layers.enumerated() {
            guard let digest = layer["digest"] as? String else { continue }
            let mediaType = (layer["mediaType"] as? String) ?? ""
            let isGzip = mediaType.contains("gzip") || mediaType.hasSuffix("+gzip") || mediaType.isEmpty
            let fname = String(format: "layer-%03d.%@", idx, isGzip ? "tar.gz" : "tar")
            let destURL = URL(fileURLWithPath: "\(tmpDir)/\(fname)")

            var req = URLRequest(url: URL(string: "\(baseURL)/blobs/\(digest)")!)
            if let tok = token { req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization") }
            let http = try downloadToFile(req, dest: destURL)
            guard http.statusCode == 200 else {
                throw NSError(domain: "vm-tr", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "failed downloading layer \(idx + 1)/\(layers.count) (HTTP \(http.statusCode))"
                ])
            }
            let sz = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? UInt64) ?? 0
            print("  layer \(idx + 1)/\(layers.count): \(fmtBytes(sz))")
            layerFiles.append((fname, isGzip))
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
            let flags = isGzip ? "-xzf" : "-xf"
            extractBlock += """
            tar \(flags) "/work/\(fname)" -C /newroot
            # Apply OCI whiteouts (.wh..wh..opq and .wh.<name>)
            find /newroot -name '.wh..wh..opq' 2>/dev/null | while read -r opq; do
              rm -f "$opq"
            done
            find /newroot -name '.wh.*' 2>/dev/null | while read -r wh; do
              dir="$(dirname "$wh")"
              base="$(basename "$wh")"
              target="${base#.wh.}"
              rm -rf "$dir/$target" "$wh"
            done

            """
        }

        let buildScript = """
        #!/bin/sh
        set -e
        /sbin/mke2fs -q -t ext4 -F -b 4096 -L vmtr-root /dev/nbd0
        mkdir -p /newroot
        mount -t ext4 /dev/nbd0 /newroot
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
        if vmtr_create(dst, diskBytes, &errBuf, errBuf.count) != 0 {
            throw NSError(domain: "vm-tr", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: errBuf)])
        }

        print("building ext4 .vmtr inside Linux 6.12 kernel...")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: selfExe)
        var pArgs = [
            "run", dst, "--headless",
            "--cpus", "2", "--memory", "512",
            "--mount", "\(tmpDir):/work:ro",
            "--cmdline", "console=hvc0 vmtr.build=/work/build.sh"
        ]
        if let k = kernelOpt { pArgs += ["--kernel", k] }
        if let r = initrdOpt { pArgs += ["--initrd", r] }
        proc.arguments = pArgs
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            try? FileManager.default.removeItem(atPath: dst)
            throw NSError(domain: "vm-tr", code: Int(proc.terminationStatus), userInfo: [
                NSLocalizedDescriptionKey: "in-guest ext4 build failed (exit \(proc.terminationStatus))"
            ])
        }

        // Tag the freshly built root with a clean 'pulled' mark
        if let s = vmtr_open(dst, 0, &errBuf, errBuf.count) {
            var gen: UInt64 = 0
            _ = vmtr_commit(s, "pulled", nil, 0, &gen, &errBuf, errBuf.count)
            vmtr_close(s)
        }

        var st = stat()
        let diskInfo = (stat(dst, &st) == 0) ? fmtBytes(UInt64(st.st_blocks) * 512) : "?"
        print("ready: \(dst) (\(diskInfo) on disk, \(sizeStr) virtual, mark=pulled)")
    }
}
