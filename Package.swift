// swift-tools-version: 5.9
import PackageDescription

var products: [Product] = [.library(name: "WinLiftCore", targets: ["WinLiftCore"])]
var targets: [Target] = [
    .target(name: "WinLiftCore"),
    .testTarget(name: "WinLiftCoreTests", dependencies: ["WinLiftCore"])
]
#if os(macOS)
products.append(.executable(name: "WinLift", targets: ["WinLift"]))
targets.append(.executableTarget(name: "WinLift", dependencies: ["WinLiftCore"]))
#endif

let package = Package(
    name: "WinLift",
    platforms: [.macOS(.v13)],
    products: products,
    targets: targets,
    swiftLanguageVersions: [.v5]
)
