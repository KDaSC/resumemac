// swift-tools-version: 5.9
import PackageDescription
#if os(macOS)
let entrypoint: [Target] = [
    .executableTarget(name:"WindowTrial", dependencies:["CodexWire","DesktopProbe"]),
    .testTarget(name:"WindowTrialTests", dependencies:["WindowTrial","CodexWire","DesktopProbe"]),
    .target(name:"DesktopProbe", dependencies:["CodexWire"]),
    .executableTarget(name:"ResumeMac", dependencies:["ResumeCore","CodexWire","DesktopProbe"]),
    .executableTarget(name:"IsolatedSend", dependencies:["ResumeCore","CodexWire"]),
    .testTarget(name:"ControllerTests", dependencies:["ResumeMac","CodexWire","DesktopProbe"])
]
let products: [Product] = [.executable(name: "ResumeMac", targets: ["ResumeMac"])]
#else
let entrypoint: [Target] = []
let products: [Product] = []
#endif
let package = Package(
    name: "ResumeMac",
    platforms: [.macOS(.v14)],
    products: products,
    targets: [.target(name: "ResumeCore"), .target(name: "CodexWire", dependencies: ["ResumeCore"]),
              .testTarget(name: "ResumeCoreTests", dependencies: ["ResumeCore"]),
              .testTarget(name: "CodexWireTests", dependencies: ["CodexWire"])] + entrypoint
)
