import AppKit
import SwiftUI

@MainActor final class ManagedWindow: NSObject, NSWindowDelegate {
    private(set) var window: NSWindow?

    func show<Content: View>(title: String, size: NSSize? = nil, visible: Bool = true,
                             @ViewBuilder content: () -> Content) {
        if window == nil {
            let created = NSWindow(contentViewController: NSHostingController(rootView: content()))
            created.title = title
            created.styleMask = [.titled, .closable, .miniaturizable]
            created.isReleasedWhenClosed = false
            created.delegate = self
            if let size { created.setContentSize(size) }
            created.center()
            window = created
        }
        if visible {
            NSApp.activate(ignoringOtherApps: true)
            window?.makeKeyAndOrderFront(nil)
        }
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        closing.contentViewController = nil
        closing.contentView = nil
        closing.delegate = nil
        window = nil
    }
}
