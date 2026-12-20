// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "BetterGestures",
    platforms: [
        .macOS(.v15),
    ],
    dependencies: [.package(url: "https://github.com/Frankw618/WindowFocusKit.git", exact: "1.1.0")],
    targets: [
        // pure gesture recognition, no appkit/swiftui/multitouchsupport dependency.
        .target(name: "GestureCore"),
        // bridge to the private MultitouchSupport.framework, listens to every device.
        .target(
            name: "MultitouchBridge",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]
        ),
        .executableTarget(
            name: "BetterGestures",
            dependencies: ["GestureCore", "MultitouchBridge", .product(name: "WindowFocusKit", package: "WindowFocusKit")]
        ),
        .testTarget(name: "GestureCoreTests", dependencies: ["GestureCore"]),
        .testTarget(name: "BetterGesturesTests", dependencies: ["BetterGestures", .product(name: "WindowFocusKit", package: "WindowFocusKit")]),
    ]
)
