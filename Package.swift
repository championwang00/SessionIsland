// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SessionIsland",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "SessionIslandCore", targets: ["SessionIslandCore"]),
        .executable(name: "SessionIsland", targets: ["SessionIsland"])
    ],
    targets: [
        .target(
            name: "SessionIslandCore",
            path: "Sources/SessionIsland",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreServices"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications")
            ]
        ),
        .executableTarget(
            name: "SessionIsland",
            dependencies: ["SessionIslandCore"],
            path: "Sources/SessionIslandMain"
        ),
        .testTarget(
            name: "SessionIslandTests",
            dependencies: ["SessionIslandCore"],
            path: "Tests/SessionIslandTests"
        )
    ]
)
