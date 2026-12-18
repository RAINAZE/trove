// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let rustReleaseDir = packageRoot
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .appendingPathComponent("trove-rs/target/release")
    .path

let package = Package(
    name: "TroveMac",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "TroveNative", targets: ["TroveNative"])
    ],
    targets: [
        .target(
            name: "CTroveFFI",
            path: "Sources/CTroveFFI",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "TroveNative",
            dependencies: ["CTroveFFI"],
            path: "Sources/TroveNative",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .unsafeFlags(["-L\(rustReleaseDir)", "-ltrove_ffi", "-lsqlite3", "-liconv", "-lcompression"]),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreText"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Security"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("Vision"),
                .linkedFramework("Accelerate"),
                .linkedFramework("CoreServices"),
                .linkedFramework("CoreML"),
                .linkedFramework("PDFKit"),
                .linkedFramework("SceneKit"),
                .linkedFramework("ModelIO"),
                .linkedFramework("WebKit"),
                .linkedFramework("Speech"),
                .linkedFramework("SoundAnalysis"),
                .linkedFramework("LocalAuthentication"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Photos"),
                .linkedFramework("CoreSpotlight"),
                .linkedFramework("Carbon"),
                .linkedFramework("NetFS"),
            ]
        ),
    ]
)
