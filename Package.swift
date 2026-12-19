// swift-tools-version: 5.9
import PackageDescription
#if os(macOS)
let entrypoint: [Target] = [.executableTarget(name: "ResumeMac", dependencies: ["ResumeCore", "CodexWire"])]
let products: [Product] = [.executable(name: "ResumeMac", targets: ["ResumeMac"])]
#else
let entrypoint: [Target] = []
let products: [Product] = []
#endif
let package = Package(
    name: "ResumeMac",
    platforms: [.macOS(.v14)],
    products: products,
    targets: [.target(name: "ResumeCore"), .target(name: "CodexWire"),
              .testTarget(name: "ResumeCoreTests", dependencies: ["ResumeCore"]),
              .testTarget(name: "CodexWireTests", dependencies: ["CodexWire"])] + entrypoint
)
