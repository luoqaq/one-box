// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "OneBox",
    platforms: [.macOS("15.2")],
    products: [
        .executable(name: "OneBox", targets: ["AppTarget"])
    ],
    targets: [
        .target(name: "HotKeys"),
        .target(name: "SelectionAssistant"),
        .target(name: "LiveCaptions"),
        .target(name: "DiskCleanup"),
        .target(name: "ToolRegistry"),
        .target(name: "ClipboardStore"),
        .target(name: "CaptureStore"),
        .target(name: "ClipboardHistory", dependencies: ["ClipboardStore"]),
        .target(name: "Annotation"),
        .target(name: "ScreenCapture", dependencies: ["Annotation", "ClipboardHistory"]),
        .target(name: "ColorPicker"),
        .target(name: "ToolLauncherUI", dependencies: ["ToolRegistry"]),
        .target(
            name: "OneBoxUI",
            dependencies: [
                "DiskCleanup",
                "HotKeys",
                "ToolRegistry",
                "ToolLauncherUI",
                "ClipboardHistory",
                "ClipboardStore",
                "CaptureStore",
                "ScreenCapture",
                "Annotation",
                "ColorPicker",
            ]
        ),
        .executableTarget(
            name: "AppTarget",
            dependencies: [
                "SelectionAssistant",
                "LiveCaptions",
                "DiskCleanup",
                "HotKeys",
                "ToolRegistry",
                "ToolLauncherUI",
                "OneBoxUI",
                "ClipboardHistory",
                "ClipboardStore",
                "CaptureStore",
                "ScreenCapture",
                "Annotation",
                "ColorPicker",
            ]
        ),
        .testTarget(name: "SelectionAssistantTests", dependencies: ["SelectionAssistant"]),
        .testTarget(name: "LiveCaptionsTests", dependencies: ["LiveCaptions"]),
        .testTarget(name: "ToolRegistryTests", dependencies: ["ToolRegistry"]),
        .testTarget(name: "HotKeysTests", dependencies: ["HotKeys", "ToolRegistry"]),
        .testTarget(name: "DiskCleanupTests", dependencies: ["DiskCleanup"]),
        .testTarget(name: "ClipboardStoreTests", dependencies: ["ClipboardStore"]),
        .testTarget(name: "CaptureStoreTests", dependencies: ["CaptureStore"]),
        .testTarget(name: "ClipboardHistoryTests", dependencies: ["ClipboardHistory"]),
        .testTarget(name: "AnnotationTests", dependencies: ["Annotation"]),
        .testTarget(name: "ScreenCaptureTests", dependencies: ["ScreenCapture"]),
        .testTarget(name: "ColorPickerTests", dependencies: ["ColorPicker"]),
        .testTarget(name: "VaultTests", dependencies: ["OneBoxUI"]),
    ],
    swiftLanguageModes: [.v5]
)
