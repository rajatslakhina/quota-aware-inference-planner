// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "QuotaPlanner",
    // Only the platforms CI is configured to build: macOS (swift build / swift test) and iOS
    // (xcodebuild, Simulator).
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "QuotaPlanner", targets: ["QuotaPlanner"]),
        .library(name: "QuotaPlannerUI", targets: ["QuotaPlannerUI"]),
    ],
    targets: [
        .target(name: "QuotaPlanner"),
        .target(name: "QuotaPlannerUI", dependencies: ["QuotaPlanner"]),
        .testTarget(name: "QuotaPlannerTests", dependencies: ["QuotaPlanner"]),
    ]
)
