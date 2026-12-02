// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SessionIsland",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SessionIsland", targets: ["SessionIsland"])
    ],
    targets: [
        .executableTarget(
            name: "SessionIsland",
            path: "Sources/SessionIsland",
            swiftSettings: [
                .unsafeFlags(["-parse-as-library"])
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("UserNotifications")
            ]
        )
    ]
)
