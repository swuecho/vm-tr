// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "vm-tr",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "vm-tr", targets: ["vm-tr"]),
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
        .executableTarget(
            name: "vm-tr",
            dependencies: ["CVMtr"],
            path: "Sources/vm-tr",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
    ]
)
