// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MotionTrans",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "motiontrans", targets: ["MotionTrans"])
    ],
    targets: [
        .executableTarget(
            name: "MotionTrans",
            path: "Sources/MotionTrans"
        ),
        .testTarget(
            name: "MotionTransTests",
            dependencies: ["MotionTrans"],
            path: "Tests/MotionTransTests"
        )
    ]
)
