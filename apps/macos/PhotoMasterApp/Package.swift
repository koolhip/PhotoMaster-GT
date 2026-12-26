// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhotoMasterApp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "PhotoMasterApp", targets: ["PhotoMasterApp"]),
        .executable(name: "PhotoMasterComparisonHelper", targets: ["PhotoMasterComparisonHelper"]),
        .executable(name: "PhotoMasterPreviewHelper", targets: ["PhotoMasterPreviewHelper"]),
    ],
    dependencies: [
        .package(path: "../PhotoKitBridge"),
    ],
    targets: [
        .executableTarget(name: "PhotoMasterComparisonHelper",
                          linkerSettings: [.linkedFramework("ImageIO"), .linkedFramework("CoreGraphics"),
                                           .linkedFramework("UniformTypeIdentifiers")]),
        .executableTarget(name: "PhotoMasterPreviewHelper",
                          linkerSettings: [.linkedFramework("ImageIO"), .linkedFramework("CoreGraphics"),
                                           .linkedFramework("UniformTypeIdentifiers")]),
        .executableTarget(name: "PhotoMasterApp", dependencies: ["PhotoKitBridge", .product(name:"PhotoMasterLocalization",package:"PhotoKitBridge")],
                          linkerSettings: [.linkedLibrary("sqlite3")]),
        .testTarget(name: "PhotoMasterAppTests", dependencies: ["PhotoMasterApp"]),
    ]
)
