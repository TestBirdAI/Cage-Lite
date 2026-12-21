// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CageLite",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6")
    ],
    targets: [
        .executableTarget(name: "CageLite", dependencies: [
            .product(name: "SwiftTerm", package: "SwiftTerm")
        ]),
        .testTarget(name: "CageLiteTests", dependencies: ["CageLite"])
    ]
)
