// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "PerfPulse",
    platforms: [.iOS(.v13)],
    products: [
        // Static library, as requested.
        .library(name: "PerfPulse", type: .static, targets: ["PerfPulse"])
    ],
    targets: [
        .target(name: "PerfPulse"),
        .testTarget(name: "PerfPulseTests", dependencies: ["PerfPulse"])
    ]
)
