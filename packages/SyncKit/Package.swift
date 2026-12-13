// swift-tools-version: 6.2
import PackageDescription

// The device sync core (docs/PLAN.md §7): records, stamps and merge, the sealed envelope,
// opaque names and key handling. Pure Swift with no transport, so it builds and tests on
// Linux. Apple platforms use CryptoKit; Linux uses swift-crypto, which implements the same
// API, so both produce and open the same envelopes.
let package = Package(
    name: "SyncKit",
    platforms: [
        .iOS("26.0"),
        .watchOS("26.0"),
        .macOS(.v15),
    ],
    products: [
        .library(name: "SyncKit", targets: ["SyncKit"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.2.0")
    ],
    targets: [
        .target(
            name: "SyncKit",
            dependencies: [
                .product(name: "Crypto", package: "swift-crypto", condition: .when(platforms: [.linux]))
            ]
        ),
        .testTarget(name: "SyncKitTests", dependencies: ["SyncKit"]),
    ],
    swiftLanguageModes: [.v6]
)
