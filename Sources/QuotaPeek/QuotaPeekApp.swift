import SwiftUI
import AppKit
import UserNotifications
import QuotaPeekCore

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    static weak var activeModel: AppModel?
    static weak var shared: AppDelegate?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        NSApp.setActivationPolicy(.accessory)
        Self.installMainMenu(target: self)
        if AppModel.supportsUserNotifications {
            UNUserNotificationCenter.current().delegate = self
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Self.activeModel?.shutdown()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    @objc func openSettingsFromMenu(_ sender: Any?) {
        Task { @MainActor in Self.activeModel?.openSettings() }
    }

    static func installMainMenu(target: AnyObject? = AppDelegate.shared) {
        guard NSApp != nil else { return }
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let settingsItem = NSMenuItem(title: L10n.text("设置…"), action: #selector(openSettingsFromMenu(_:)), keyEquivalent: ",")
        settingsItem.target = target
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.text("隐藏 QuotaPeek"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: L10n.text("退出 QuotaPeek"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: L10n.text("编辑"))
        editMenu.addItem(withTitle: L10n.text("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: L10n.text("重做"), action: Selector(("redo:")), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.text("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.text("复制"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.text("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.text("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        let windowMenuItem = NSMenuItem()
        let windowMenu = NSMenu(title: L10n.text("窗口"))
        windowMenu.addItem(withTitle: L10n.text("关闭"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: L10n.text("最小化"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenuItem.submenu = windowMenu
        mainMenu.addItem(windowMenuItem)

        NSApp.mainMenu = mainMenu
    }
}

@main struct QuotaPeekApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model: AppModel

    init() {
        let appModel = AppModel()
        AppDelegate.activeModel = appModel
        _model = StateObject(wrappedValue: appModel)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: model).onAppear { model.refreshIfNeeded() }
        } label: {
            StatusBarLabel(provider: model.preferences.pinnedMetric.isEmpty ? nil : model.preferences.pinnedProvider,
                           value: model.menuValue(at: model.currentDate))
                .help(model.menuTitle(at: model.currentDate))
                .accessibilityLabel(model.menuTitle(at: model.currentDate))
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
