// swift-tools-version: 6.4
import PackageDescription

// prismhdr: native hdr capture viewer for the elgato 4k x (and any other uvc capture card)
// targets:
//   CElgatoUSB   - tiny c shim around IOKit usb ep0 control transfers + hotplug matching
//   PrismHDRCore - pure swift: at protocol, cta-861 infoframe parsing, hdr math, settings, the usb controller
//   PrismHDR     - the swiftui + metal app itself
let package = Package(
    name: "PrismHDR",
    platforms: [.macOS(.v27)],
    products: [
        .executable(name: "PrismHDR", targets: ["PrismHDR"]),
        .library(name: "PrismHDRCore", targets: ["PrismHDRCore"]),
    ],
    targets: [
        .target(
            name: "CElgatoUSB",
            path: "Sources/CElgatoUSB",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .target(
            name: "PrismHDRCore",
            dependencies: ["CElgatoUSB"],
            path: "Sources/PrismHDRCore"
        ),
        .executableTarget(
            name: "PrismHDR",
            dependencies: ["PrismHDRCore", "CElgatoUSB"],
            path: "Sources/PrismHDR",
            // StandbyOptics.metal (swiftui stitchable standby backdrop) only ships inside build-app.sh's
            // default.metallib, excluded here so swiftpm doesn't flag it as an unhandled file
            exclude: ["Shaders/StandbyOptics.metal"],
            // the .metal file gets copied as a plain resource so `swift run` can compile it at runtime,
            // build-app.sh precompiles it into default.metallib for the real .app
            resources: [.copy("Shaders/HDRShaders.metal")],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AppKit"),
            ]
        ),
        .testTarget(
            name: "PrismHDRTests",
            dependencies: ["PrismHDRCore"],
            path: "Tests/PrismHDRTests"
        ),
    ]
)
