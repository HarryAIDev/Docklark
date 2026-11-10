// swift-tools-version: 6.2
import PackageDescription

// Set false in the release after the one-time migration window. Release builds then contain no Keychain backend.
let includesLegacyKeychainMigration = true

var dependencies: [Package.Dependency] = []
var products: [Product] = [.library(name: "SessionCore", targets: ["SessionCore"]),
    .executable(name: "ZModemProbe", targets: ["ZModemProbe"])]
var targets: [Target] = [
    .target(name: "CSafeFiles", publicHeadersPath: "include"),
    .target(name: "SessionCore", dependencies: ["CSafeFiles"], resources: [.process("Resources")]),
    .executableTarget(name: "ZModemProbe", dependencies: ["SessionCore"]),
    .testTarget(name: "SessionCoreTests", dependencies: ["SessionCore"])
]

// Linux is used ONLY for portable unit tests, not as an application target.
#if os(macOS)
dependencies.append(.package(path: "Vendor/SwiftTerm"))
products.append(.executable(name: "Docklark", targets: ["Docklark"]))
targets.append(.executableTarget(
    name: "Docklark",
    dependencies: ["SessionCore", "CSafeFiles", .product(name: "SwiftTerm", package: "SwiftTerm")],
    swiftSettings: includesLegacyKeychainMigration ? [.define("DOCKLARK_LEGACY_CREDENTIAL_MIGRATION")] : [],
    linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("Security")]
))
targets.append(.testTarget(name: "DocklarkTests", dependencies: ["Docklark", "SessionCore", "CSafeFiles"]))
#endif

let package = Package(
    name: "Docklark",
    defaultLocalization: "en",
    platforms: [.macOS("27.0")], // Initial validation target, not a claim of older OS support.
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
