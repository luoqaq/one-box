import AppKit
import DiskCleanup
import OneBoxUI

if CommandLine.arguments.dropFirst().first == "vault" {
    exit(runVault(Array(CommandLine.arguments.dropFirst(2))))
}

if CommandLine.arguments.dropFirst().first == "--gui-task" {
    exit(MainActor.assumeIsolated {
        KeepAwakeController.shared.runGUITask(Array(CommandLine.arguments.dropFirst(2)))
    })
}

// OneBox 应用入口：菜单栏常驻；Dock 可见性由 AppSettings.showInDock 决定（默认隐藏）。
let app = NSApplication.shared
// The separately signed preview must never initialize the regular stores, clipboard or hotkeys.
let delegate: NSApplicationDelegate = MainActor.assumeIsolated {
    if Bundle.main.bundleIdentifier == "com.onebox.captions-preview" { return CaptionPreviewDelegate() }
    return AppDelegate()
}
app.delegate = delegate
app.run()
