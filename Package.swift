// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "vm-tr",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "vm-tr", targets: ["vm-tr"]),
        .library(name: "VmtrHost", targets: ["VmtrHost"]),
    ],
    targets: [
        .target(
            name: "CVMtr",
            path: "Sources/CVMtr",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-O2", "-Wall", "-Wextra"])
            ]
        ),
        // What the CLI, the web page and the Mac app (app/) share: running VMs, their consoles and their files.
        .target(
            name: "VmtrHost",
            dependencies: ["CVMtr"],
            path: "Sources/VmtrHost",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "vm-tr",
            dependencies: ["CVMtr", "VmtrHost"],
            path: "Sources/vm-tr",
            // Compiled into the binary, which stays a single file.
            resources: [.embedInCode("ui/index.html")],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
    ]
)
