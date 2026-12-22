// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Borepath",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "BorepathCore", resources: [.copy("host-key-askpass")]),
        .testTarget(name: "BorepathCoreTests", dependencies: ["BorepathCore"])
    ]
)

#if os(macOS)
package.products.append(.executable(name: "Borepath", targets: ["Borepath"]))
package.targets.append(.executableTarget(
    name: "Borepath", dependencies: ["BorepathCore"], resources: [.process("Art")]
))
#endif
