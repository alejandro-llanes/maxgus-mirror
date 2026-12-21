// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "MaxgusMirror",
    platforms: [
        .macOS(.v15),
    ],
    products: [
        .library(name: "MaxgusProtocol", targets: ["MaxgusProtocol"]),
        .library(name: "MaxgusTransport", targets: ["MaxgusTransport"]),
        .library(name: "MaxgusCompositor", targets: ["MaxgusCompositor"]),
        .executable(name: "MaxgusMirrorApp", targets: ["MaxgusMirrorApp"]),
        .executable(name: "MaxgusAppProxy", targets: ["MaxgusAppProxy"]),
        .executable(name: "mxmcli", targets: ["mxmcli"]),
    ],
    targets: [
        .target(
            name: "MaxgusProtocol"
        ),
        .target(
            name: "MaxgusTransport",
            dependencies: ["MaxgusProtocol"]
        ),
        .target(
            name: "MaxgusCompositor",
            dependencies: ["MaxgusProtocol"]
        ),
        .executableTarget(
            name: "MaxgusMirrorApp",
            dependencies: [
                "MaxgusProtocol",
                "MaxgusTransport",
                "MaxgusCompositor",
            ]
        ),
        .executableTarget(
            name: "MaxgusAppProxy",
            dependencies: [
                "MaxgusProtocol",
                "MaxgusTransport",
                "MaxgusCompositor",
            ]
        ),
        .executableTarget(
            name: "mxmcli",
            dependencies: [
                "MaxgusProtocol",
                "MaxgusTransport",
                "MaxgusCompositor",
            ]
        ),
        .testTarget(
            name: "MaxgusProtocolTests",
            dependencies: [
                "MaxgusProtocol",
                "MaxgusTransport",
                "MaxgusCompositor",
            ]
        ),
    ]
)
