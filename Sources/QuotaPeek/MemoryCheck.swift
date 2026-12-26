import AppKit
import Darwin
import SwiftUI
import QuotaPeekCore

private final class WeakObject {
    weak var value: AnyObject?
    init(_ value: AnyObject?) { self.value = value }
}

@MainActor enum MemoryCheck {
    static func run(model: AppModel) async {
        guard model.isDemo else { return }
        let savedPreferences = UserDefaults.standard.data(forKey: "preferences")
        let savedLanguage = UserDefaults.standard.string(forKey: "appLanguage")
        let menu = ManagedWindow()
        let settings = ManagedWindow()
        var references: [WeakObject] = []
        var succeeded = false
        do {
            for round in 0..<320 {
                autoreleasepool {
                    let scheme: ColorScheme = round.isMultiple(of: 2) ? .light : .dark
                    menu.show(title: "Memory check", visible: false) {
                        MenuPanel(model: model).environment(\.colorScheme, scheme)
                    }
                    settings.show(title: "Memory check", size: NSSize(width: 720, height: 520), visible: false) {
                        SettingsPanel(model: model, initialPage: SettingsPage.allCases[round % SettingsPage.allCases.count])
                            .environment(\.colorScheme, scheme)
                    }
                    for owner in [menu, settings] {
                        references.append(WeakObject(owner.window))
                        references.append(WeakObject(owner.window?.contentViewController))
                        references.append(WeakObject(owner.window?.contentView))
                        owner.window?.contentView?.layoutSubtreeIfNeeded()
                    }
                }
                try await Task.sleep(nanoseconds: 30_000_000)
                model.coordinator.showDemo(AppModel.demoSnapshots())
                let provider = Provider.allCases[round % Provider.allCases.count]
                if let metric = model.coordinator.states[provider]?.snapshot?.metrics.first { model.pin(provider, metric: metric) }
                if round.isMultiple(of: 10) {
                    model.setLanguage(AppLanguage.allCases[(round / 10) % AppLanguage.allCases.count])
                }
                autoreleasepool {
                    for owner in [menu, settings] {
                        if let view = owner.window?.contentView,
                           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                            view.cacheDisplay(in: view.bounds, to: bitmap)
                        }
                    }
                    menu.close(); settings.close()
                }
                try await Task.sleep(nanoseconds: 30_000_000)
                if round == 19 { log("Memory phase: baseline") }
                if (round + 1).isMultiple(of: 50) {
                    references.removeAll { $0.value == nil }
                    log("Memory cycles: \(round + 1), pending weak references: \(references.count)")
                }
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
            references.removeAll { $0.value == nil }
            guard references.isEmpty else { throw CheckFailure.retainedViews(references.count) }
            // 单独验证模型释放时，定时器和观察者不会继续持有它。
            var temporary: AppModel? = AppModel(startupActions: false)
            weak var releasedModel = temporary
            temporary = nil
            guard releasedModel == nil else { throw CheckFailure.retainedViews(1) }
            guard savedPreferences == UserDefaults.standard.data(forKey: "preferences"),
                  savedLanguage == UserDefaults.standard.string(forKey: "appLanguage") else { throw CheckFailure.preferencesChanged }
            log("Memory lifecycle: passed; 640 windows and their hosting views released")
            log("Memory phase: idle")
            for _ in 0..<18 { try await Task.sleep(nanoseconds: 10_000_000_000) }
            log("Memory check: passed")
            succeeded = true
        } catch { log("Memory check: failed: \(error)") }
        menu.close(); settings.close()
        model.shutdown()
        if succeeded { NSApp.terminate(nil) } else { Darwin.exit(1) }
    }

    private static func log(_ message: String) {
        FileHandle.standardOutput.write(Data((message + "\n").utf8))
    }
    private enum CheckFailure: Error {
        case retainedViews(Int)
        case preferencesChanged
    }
}
