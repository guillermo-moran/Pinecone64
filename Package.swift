// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Pinecone64",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "ARM64Interpreter", targets: ["ARM64Interpreter"])
    ],
    targets: [
        .target(name: "ARM64VizNative"),
        .target(name: "ARM64Interpreter", dependencies: ["ARM64VizNative"]),
        .testTarget(name: "ARM64InterpreterTests", dependencies: ["ARM64Interpreter"])
    ]
)
