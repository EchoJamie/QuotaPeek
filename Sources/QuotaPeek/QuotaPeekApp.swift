import SwiftUI
import AppKit
import QuotaPeekCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    func applicationDidFinishLaunching(_ notification: Notification) { NSApp.setActivationPolicy(.accessory) }
    func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }
}

@main struct QuotaPeekApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: model).onAppear { model.refreshIfNeeded() }
        } label: {
            StatusBarLabel(provider: model.preferences.pinnedMetric.isEmpty ? nil : model.preferences.pinnedProvider,
                           value: model.menuValue(at: model.currentDate))
                .help(model.menuTitle(at: model.currentDate))
                .accessibilityLabel(model.menuTitle(at: model.currentDate))
                .onAppear { delegate.model = model }
        }
        .menuBarExtraStyle(.window)
    }
}

struct StatusBarLabel: View {
    let provider: Provider?
    let value: String
    var body: some View {
        HStack(spacing: 4) {
            if let provider, let image = ProviderIcon.statusBarImage(for: provider) {
                Image(nsImage: image)
            } else {
                Image(systemName: "chart.pie.fill")
            }
            if !value.isEmpty { Text(verbatim: value).monospacedDigit() }
        }
        .fixedSize()
    }
}
