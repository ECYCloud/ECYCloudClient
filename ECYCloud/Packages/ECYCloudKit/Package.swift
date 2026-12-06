// swift-tools-version: 6.0
import Foundation
import PackageDescription

let testsDirectory = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Tests/ECYCloudKitTests").path
var targets: [Target] = [.target(name: "ECYCloudKit", resources: [.process("Resources")])]
if FileManager.default.fileExists(atPath: testsDirectory) {
    targets.append(.testTarget(name: "ECYCloudKitTests", dependencies: ["ECYCloudKit"]))
}

let package = Package(
    name: "ECYCloudKit",
    platforms: [.iOS(.v17), .macOS(.v14), .tvOS(.v17), .visionOS(.v1)],
    products: [.library(name: "ECYCloudKit", targets: ["ECYCloudKit"])],
    targets: targets
)
