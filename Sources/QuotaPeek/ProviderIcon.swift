import SwiftUI
import AppKit
import QuotaPeekCore

struct ProviderIcon: View {
    let provider: Provider
    var size: CGFloat = 22

    private static let images: [Provider: NSImage] = {
        let bundle = Bundle.main.url(forResource: "QuotaPeek_QuotaPeek", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? Bundle.module
        return Dictionary(uniqueKeysWithValues: Provider.allCases.compactMap { provider in
            guard let url = bundle.url(forResource: provider.rawValue, withExtension: "svg"),
                  let image = NSImage(contentsOf: url) else { return nil }
            image.size = NSSize(width: 24, height: 24)
            return (provider, image)
        })
    }()

    private static let statusBarImages: [Provider: NSImage] = images.mapValues { source in
        let image = source.copy() as! NSImage
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        return image
    }

    static func statusBarImage(for provider: Provider) -> NSImage? { statusBarImages[provider] }

    static var hasAllResources: Bool { images.count == Provider.allCases.count }

    var body: some View {
        Group {
            if let image = Self.images[provider] {
                Image(nsImage: image)
                    .resizable()
                    .renderingMode(provider == .codex ? .template : .original)
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "questionmark.square.dashed").resizable().scaledToFit()
            }
        }
        .foregroundStyle(.primary)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
