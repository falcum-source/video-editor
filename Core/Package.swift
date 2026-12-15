// swift-tools-version:5.9
import PackageDescription

// The editor's model and edit rules: plain Swift with no Apple frameworks, so it is tested on any machine.
let package = Package(
    name: "EditorCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [.library(name: "EditorCore", targets: ["EditorCore"])],
    targets: [
        .target(name: "EditorCore"),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
    ]
)
