// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PhotoKitBridge",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [.library(name: "PhotoKitBridge", targets: ["PhotoKitBridge"]), .library(name:"PhotoMasterLocalization",targets:["PhotoMasterLocalization"])],
    targets: [
        .target(name:"PhotoMasterLocalization",resources:[.copy("Resources/Catalogs")]),
        .target(name: "PhotoKitBridge",dependencies:["PhotoMasterLocalization"]),
        .testTarget(name: "PhotoKitBridgeTests", dependencies: ["PhotoKitBridge"]),
        .testTarget(name:"PhotoMasterLocalizationTests",dependencies:["PhotoMasterLocalization"]),
    ]
)
