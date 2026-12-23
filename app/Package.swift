// swift-tools-version: 6.0
import PackageDescription

// The Mac app, in a package of its own so that the vm-tr command keeps building without dependencies.
let package = Package(
    name: "vm-tr-app",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "vm-tr", path: ".."),
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0"),
    ],
    targets: [
        .executableTarget(
            name: "VMTrApp",
            dependencies: [
                .product(name: "VmtrHost", package: "vm-tr"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
