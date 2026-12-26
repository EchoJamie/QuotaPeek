import AppKit
import SwiftUI

@MainActor final class ManagedWindow: NSObject, NSWindowDelegate {
    private static var visibleWindows = Set<ObjectIdentifier>()
    private(set) var window: NSWindow?

    func show<Content: View>(title: String, size: NSSize? = nil, visible: Bool = true,
                             @ViewBuilder content: () -> Content) {
        let createdNew = window == nil
        if createdNew {
            let created = NSWindow(contentViewController: NSHostingController(rootView: content()))
            created.title = title
            created.styleMask = [.titled, .closable, .miniaturizable]
            created.collectionBehavior.insert(.moveToActiveSpace)
            created.isReleasedWhenClosed = false
            created.delegate = self
            if let size { created.setContentSize(size) }
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let visibleFrame = screen?.visibleFrame {
                let frame = created.frame
                created.setFrameOrigin(NSPoint(
                    x: visibleFrame.midX - frame.width / 2,
                    y: visibleFrame.midY - frame.height / 2
                ))
            } else {
                created.center()
            }
            window = created
        }
        if visible, let window {
            Self.visibleWindows.insert(ObjectIdentifier(window))
            if NSApp.activationPolicy() != .regular {
                NSApp.setActivationPolicy(.regular)
            }
            let wasMiniaturized = window.isMiniaturized
            if wasMiniaturized {
                window.deminiaturize(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            if createdNew || wasMiniaturized {
                window.makeFirstResponder(nil)
            }
        }
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        closing.endEditing(for: nil)
        let identifier = ObjectIdentifier(closing)
        closing.contentViewController = nil
        closing.contentView = nil
        closing.delegate = nil
        window = nil
        if Self.visibleWindows.remove(identifier) != nil, Self.visibleWindows.isEmpty,
           NSApp.activationPolicy() != .accessory {
            NSApp.setActivationPolicy(.accessory)
        }
    }
}
