// swift-tools-version: 5.9
import PackageDescription

let strict: [SwiftSetting] = [.enableExperimentalFeature("StrictConcurrency")]

let package = Package(
    name: "SteadyOLED",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "SteadyOLEDCore", targets: ["SteadyOLEDCore"]),
        .executable(name: "SteadyOLED", targets: ["SteadyOLED"])
    ],
    targets: [
        // Pure maths, codecs and the restore sequence. No AppKit, no private frameworks.
        .target(name: "SteadyOLEDCore", swiftSettings: strict),
        .executableTarget(name: "SteadyOLED", dependencies: ["SteadyOLEDCore"], swiftSettings: strict),
        .testTarget(name: "SteadyOLEDCoreTests", dependencies: ["SteadyOLEDCore"], swiftSettings: strict),
        // Drives the real controller against a simulated panel to check engage and release order.
        .testTarget(name: "SteadyOLEDTests", dependencies: ["SteadyOLED", "SteadyOLEDCore"], swiftSettings: strict)
    ]
)
