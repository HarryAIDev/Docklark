// swift-tools-version: 6.2
import PackageDescription

var dependencies: [Package.Dependency] = []
var products: [Product] = [.library(name: "SessionCore", targets: ["SessionCore"])]
var targets: [Target] = [
    .target(name: "SessionCore"),
    .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore"])
]

// Linux is used ONLY for portable unit tests, not as an application target.
#if os(macOS)
dependencies.append(.package(
    url: "https://github.com/migueldeicaza/SwiftTerm.git",
    revision: "2dad6a1e516f755bed77cf9bbd09455062f54758" // v1.99.0 preview
))
products.append(.executable(name: "XShellMac", targets: ["XShellMac"]))
targets.append(.executableTarget(
    name: "XShellMac",
    dependencies: ["SessionCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
    linkerSettings: [.linkedFramework("AppKit")]
))
#endif

let package = Package(
    name: "XShellMac",
    platforms: [.macOS("27.0")], // Initial validation target, not a claim of older OS support.
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
