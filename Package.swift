// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Chromari",
    platforms: [.macOS("15.4")],
    targets: [
        .executableTarget(
            name: "Chromari",
            path: "Sources/Chromari",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedLibrary("sqlite3"),
            ]
        )
    ]
)
