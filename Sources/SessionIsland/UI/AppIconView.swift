import AppKit
import SwiftUI

@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    private var cache: [SessionProviderKind: NSImage] = [:]

    private init() {}

    func icon(for provider: SessionProviderKind) -> NSImage? {
        if let cached = cache[provider] {
            return cached
        }
        let path = provider.appPath
        guard FileManager.default.fileExists(atPath: path) else {
            return nil
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: 64, height: 64)
        cache[provider] = img
        return img
    }
}

struct ProviderAppIconView: View {
    let provider: SessionProviderKind
    let size: CGFloat

    var body: some View {
        Group {
            if let nsImage = AppIconCache.shared.icon(for: provider) {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: max(3, size * 0.22), style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: max(3, size * 0.22), style: .continuous)
                    .fill(provider.accentColor.opacity(0.18))
                    .frame(width: size, height: size)
                    .overlay(
                        Image(systemName: provider.symbolName)
                            .font(.system(size: size * 0.45, weight: .semibold))
                            .foregroundStyle(provider.accentColor)
                    )
            }
        }
    }
}
