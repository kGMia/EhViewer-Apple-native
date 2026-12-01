// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "EhDownload",
    platforms: [
        .iOS("26.0"),
        .macOS("26.0"),
    ],
    products: [
        .library(name: "EhDownload", targets: ["EhDownload"]),
    ],
    dependencies: [
        .package(path: "../EhCore"),
        .package(path: "../EhSpider"),
    ],
    targets: [
        .target(
            name: "EhDownload",
            dependencies: [
                .product(name: "EhModels", package: "EhCore"),
                .product(name: "EhDatabase", package: "EhCore"),
                .product(name: "EhSettings", package: "EhCore"),
                .product(name: "EhSpider", package: "EhSpider"),
            ],
            path: "Sources"
        ),
    ]
)
