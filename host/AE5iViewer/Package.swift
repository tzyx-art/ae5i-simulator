// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AE5iViewer",
    platforms: [.macOS(.v12)],
    products: [
        .executable(name: "AE5iViewer", targets: ["AE5iViewer"])
    ],
    targets: [
        .executableTarget(
            name: "AE5iViewer",
            path: "Sources/AE5iViewer",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Foundation")
            ]
        )
    ]
)
