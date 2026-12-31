import SwiftUI
import UIKit

enum Style {
    static let page: CGFloat = 18
    static let gap: CGFloat = 12
    static let card: CGFloat = 28
    static var quiet: Color { Color(uiColor: .secondarySystemFill) }
    static let accent = Color(uiColor: UIColor { traits in
        let highContrast = traits.accessibilityContrast == .high
        if traits.userInterfaceStyle == .dark {
            return highContrast ? UIColor(red: 0.90, green: 0.82, blue: 1, alpha: 1)
                                : UIColor(red: 0.79, green: 0.66, blue: 1, alpha: 1)
        }
        return highContrast ? UIColor(red: 0.32, green: 0.11, blue: 0.62, alpha: 1)
                            : UIColor(red: 0.46, green: 0.21, blue: 0.79, alpha: 1)
    })
}

struct SourceButtonStyle: ButtonStyle {
    var primary = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 56)
            .foregroundStyle(primary ? Color(uiColor: .systemBackground) : Color.primary)
            .background(primary ? Color.primary : Style.quiet, in: Capsule())
            .opacity(configuration.isPressed ? 0.76 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

struct CoverButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.976 : 1)
            .opacity(configuration.isPressed ? 0.84 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

@MainActor
private final class CoverLoader: ObservableObject {
    @Published var image: UIImage?
    @Published var unavailable = false
    private var ticket: ImageTicket?
    private var identity: String?
    private var version = 0

    func start(_ item: MediaItem, pixels: CGFloat) {
        guard pixels.isFinite, pixels > 1 else { return }
        ticket?.cancel()
        if identity != item.id { image = nil }
        version += 1
        let request = version
        identity = item.id
        unavailable = false
        ticket = ImagePipeline.shared.request(item, pixels: CGSize(width: pixels, height: pixels),
                                               mode: .thumbnail) { [weak self] image in
            guard let self, request == version else { return }
            if let image { self.image = image }
            self.unavailable = self.image == nil
            self.ticket = nil
        }
    }

    func stop() {
        version += 1
        ticket?.cancel()
        ticket = nil
        image = nil
    }
}

struct Cover: View {
    let item: MediaItem
    @StateObject private var loader = CoverLoader()
    @Environment(\.displayScale) private var scale

    var body: some View {
        GeometryReader { proxy in
            let side = max(1, proxy.size.width)
            ZStack {
                Color(uiColor: .secondarySystemBackground)
                if let image = loader.image {
                    Image(uiImage: image).resizable().scaledToFill().frame(width: side, height: side).clipped()
                } else if loader.unavailable {
                    Image(systemName: "exclamationmark.circle").font(.title2).foregroundStyle(.secondary)
                }
            }
            .frame(width: side, height: side)
            .onAppear { loader.start(item, pixels: (side * scale).rounded()) }
            .onChange(of: (side * scale).rounded()) { _, target in
                loader.start(item, pixels: target)
            }
            .onChange(of: item.imageRevision) { _, _ in
                loader.stop()
                loader.start(item, pixels: (side * scale).rounded())
            }
            .onDisappear { loader.stop() }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

struct AlbumTile: View {
    let album: Album
    let pinned: Bool
    let folder: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let item = album.items.first {
                Cover(item: item)
                    .id(item.id)
                    .overlay(alignment: .bottomLeading) {
                        LinearGradient(colors: [.clear, .black.opacity(0.38)],
                                       startPoint: UnitPoint(x: 0.5, y: 0.63), endPoint: .bottom)
                            .overlay(alignment: .bottomLeading) {
                                Image(systemName: pinned ? "pin.fill" :
                                        (album.kind?.symbol ?? (folder ? "folder.fill" : "rectangle.stack.fill")))
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .shadow(color: .black.opacity(0.15), radius: 2)
                                    .padding(15)
                            }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: Style.card, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: Style.card, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                    }
            } else {
                RoundedRectangle(cornerRadius: Style.card, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemFill))
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        Image(systemName: pinned ? "pin" : "rectangle.stack")
                            .font(.largeTitle).foregroundStyle(.secondary)
                    }
                    .accessibilityHidden(true)
            }
            Text(verbatim: album.title)
                .font(.headline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .truncationMode(.middle)
                .padding(.top, 9)
            Text(verbatim: album.items.count.formatted())
                .font(.subheadline).foregroundStyle(.secondary)
                .monospacedDigit().padding(.top, 2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
