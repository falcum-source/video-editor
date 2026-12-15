// swift-tools-version:5.9
import PackageDescription

// The editor's model and edit rules: plain Swift with no Apple frameworks, so it is tested on any machine.
let package = Package(
    name: "EditorCore",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "EditorCore", targets: ["EditorCore"]),
        // The helper program the Windows app runs to use the same edit rules (see EditorSession).
        .executable(name: "EditorService", targets: ["EditorService"]),
    ],
    targets: [
        .target(name: "EditorCore"),
        .target(name: "EditorSession", dependencies: ["EditorCore"]),
        .executableTarget(name: "EditorService", dependencies: ["EditorSession"]),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore", "EditorSession"]),
    ]
)
