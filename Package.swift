// swift-tools-version: 5.10
import PackageDescription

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
                .linkedFramework("Vision")
            ]
        )
    ]
)
