import AppKit
import LiveCaptions
import SwiftUI
import SelectionAssistant
import OneBoxUI

@MainActor
final class SelectionController {
    var openSettings: () -> Void = {}
    private var enabled = false
    private var monitor: Any?
    private var local: Any?
    private var activation: NSObjectProtocol?
    private var gesture: (pid_t, CGPoint)?
    private var pending: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var panel: NSPanel?
    private let queue = DispatchQueue(label: "onebox.selection.ax", qos: .userInitiated)
    private var generation = 0

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if !enabled {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let local { NSEvent.removeMonitor(local) }
            if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
            monitor = nil; local = nil; activation = nil
            dismiss()
            LocalTranslation.releaseIdleModel()
            return
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .scrollWheel, .keyDown]) { [weak self] event in
            self?.handle(event)
        }
        local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
            if let self, self.panel != nil, event.window !== self.panel || (event.type == .keyDown && event.keyCode == 53) {
                self.dismiss()
            }
            return event
        }
        activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.dismiss() }
        }
    }

    private var sourcePID: pid_t? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              let id = front.bundleIdentifier, SelectionSettings.allowed(id), AccessibilityPermission.isTrusted else { return nil }
        return front.processIdentifier
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            dismiss()
            if let pid = sourcePID, let point = event.cgEvent?.location { gesture = (pid, point) }
        case .leftMouseUp:
            defer { gesture = nil }
            guard let (pid, start) = gesture, pid == sourcePID, let end = event.cgEvent?.location,
                  event.clickCount >= 2 || hypot(end.x - start.x, end.y - start.y) > 3 else { return }
            let anchor = NSEvent.mouseLocation
            let ticket = generation
            pending = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, let self, self.sourcePID == pid else { return }
                let text: String? = await withCheckedContinuation { continuation in
                    self.queue.async { continuation.resume(returning: AccessibleSelection.read(pid: pid, start: start, end: end)) }
                }
                guard !Task.isCancelled, self.generation == ticket, self.sourcePID == pid, let text,
                      let selection = Selection(text, allowSearch: UserDefaults.standard.bool(forKey: SelectionSettings.searchKey)) else { return }
                self.show(selection, at: anchor)
            }
        default:
            if gesture != nil || pending != nil || panel != nil { dismiss() }
        }
    }

    private func show(_ item: Selection, at anchor: CGPoint) {
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(anchor) }),
              let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return }
        let window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isFloatingPanel = true
        window.level = .popUpMenu
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        window.hidesOnDeactivate = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        let shadow = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        shadow.isReleasedWhenClosed = false
        shadow.isOpaque = false
        shadow.backgroundColor = .clear
        shadow.hasShadow = false
        shadow.hidesOnDeactivate = false
        shadow.ignoresMouseEvents = true
        shadow.collectionBehavior = window.collectionBehavior
        shadow.level = window.level
        let shadowView = NSHostingView(rootView: SelectionShadow())
        shadowView.sizingOptions = []
        shadow.contentView = shadowView
        let layout: (CGSize) -> Void = { [weak window, weak shadow] size in
            let frame = Selection.frame(size: size, anchor: anchor, visible: screen.visibleFrame)
            window?.setFrame(frame, display: true)
            shadow?.setFrame(frame.insetBy(dx: -SelectionShadow.inset, dy: -SelectionShadow.inset), display: true)
        }
        panel = window
        let name = app.localizedName ?? id
        let content = SelectionBubble(item: item, sourceName: name, excludeSource: { [weak self] in
            SelectionScope().exclude(id, name: name)
            self?.dismiss()
        }, openSettings: openSettings, dismiss: { [weak self] in self?.dismiss() },
            hover: { [weak self] inside in self?.expireBar(paused: inside) },
            resize: layout)
        let host = NSHostingView(rootView: content)
        let size = host.fittingSize
        host.sizingOptions = []
        window.contentView = host
        layout(size)
        window.orderFrontRegardless()
        window.addChildWindow(shadow, ordered: .below)
        expireBar(paused: false)
    }

    private func expireBar(paused: Bool) {
        expiry?.cancel()
        guard !paused else { return }
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled { self?.dismiss() }
        }
    }

    private func dismiss() {
        generation &+= 1
        gesture = nil
        pending?.cancel(); pending = nil
        expiry?.cancel(); expiry = nil
        for child in panel?.childWindows ?? [] {
            panel?.removeChildWindow(child)
            child.orderOut(nil)
        }
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}
