// swift-tools-version: 5.10
import Foundation
import PackageDescription

let infoPlistPath = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Info.plist")
    .path

let package = Package(
    name: "AgyDesktop",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "AgyDesktop", targets: ["AgyDesktop"])
    ],
    targets: [
        .executableTarget(
            name: "AgyDesktop",
            path: "Sources/AgyDesktopApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision"),
                .unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist", "-Xlinker", infoPlistPath])
            ]
        )
    ]
)
