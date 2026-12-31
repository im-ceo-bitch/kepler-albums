import SwiftUI
import UIKit

struct MemoriesScreen: View {
    let index: MemoryIndex
    let pulse: Int
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.verticalSizeClass) private var vertical

    var body: some View {
        Group {
            if let first = index.albums.first {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 7) {
                            AlbumsLiveIcon(size: 32, pulse: pulse)
                            Text(verbatim: index.today)
                                .font(.headline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, Style.gap)

                        card(first, featured: true)

                        if index.albums.count > 1 {
                            Text(L("From the archive", "Из архива"))
                                .font(.title2.bold())
                                .accessibilityAddTraits(.isHeader)
                                .padding(.top, 30)
                                .padding(.bottom, Style.gap)
                            LazyVGrid(columns: columns, alignment: .leading, spacing: 21) {
                                ForEach(index.albums.dropFirst()) { album in
                                    card(album, featured: false)
                                }
                            }
                        }
                        if index.usesFileDates {
                            Text(L("Dates in this folder come from the files and may differ from capture dates.",
                                   "В этой папке подборки составлены по датам файлов. Даты съёмки могут отличаться."))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 24)
                        }
                    }
                    .padding(.horizontal, Style.page)
                    .padding(.bottom, 32)
                    .frame(maxWidth: 840, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            } else {
                ContentUnavailableView {
                    VStack(spacing: 12) {
                        AlbumsLiveIcon(size: 68, pulse: pulse)
                        Text(L("No memories yet", "Пока нет воспоминаний"))
                            .font(.title2.bold())
                    }
                } description: {
                    Text(L("Photos and videos from earlier days appear here. Screenshots and screen recordings are included only if marked as favorites.",
                           "Здесь появятся фото и видео за прошлые дни. Снимки и записи экрана попадут сюда только из «Избранного»."))
                }
            }
        }
        .navigationTitle(L("Memories", "Воспоминания"))
    }

    private var columns: [GridItem] {
        let count = type.isAccessibilitySize ? 1 : (vertical == .compact ? 3 : 2)
        return Array(repeating: GridItem(.flexible(), spacing: Style.gap, alignment: .top), count: count)
    }

    private func card(_ album: Album, featured: Bool) -> some View {
        let details = index.details[album.id]
        let overlayTitle = featured && !type.isAccessibilitySize
        let ratio: CGFloat = featured ? (vertical == .compact ? 2.6 : 1.08) : 1
        let shape = RoundedRectangle(cornerRadius: Style.card, style: .continuous)
        return NavigationLink(value: album.id) {
            VStack(alignment: .leading, spacing: 9) {
                Color(uiColor: .secondarySystemBackground)
                    .aspectRatio(ratio, contentMode: .fit)
                    .overlay {
                        MemoryArtwork(candidates: details?.covers ?? [])
                            .id(details?.covers.map(\.id) ?? [])
                            .id(details?.covers.map(\.imageRevision) ?? [])
                    }
                    .overlay(alignment: .bottomLeading) {
                        if overlayTitle {
                            LinearGradient(colors: [.clear, .black.opacity(0.78)],
                                           startPoint: UnitPoint(x: 0.5, y: 0.28),
                                           endPoint: .bottom)
                                .overlay(alignment: .bottomLeading) {
                                    caption(album, details: details, overArtwork: true)
                                        .padding(20)
                                }
                        }
                    }
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75) }
                if !overlayTitle { caption(album, details: details, overArtwork: false) }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(CoverButtonStyle())
    }

    private func caption(_ album: Album, details: MemoryIndex.Details?, overArtwork: Bool) -> some View {
        let count = album.items.count
        let text = [details?.subtitle ?? "", quantity(count)].filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: album.title)
                .font(overArtwork ? .title.bold() : .headline)
                .foregroundStyle(overArtwork ? Color.white : Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: text)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(overArtwork ? Color.white.opacity(0.94) : Color.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func quantity(_ count: Int) -> String {
        let unit: String
        switch (count % 100, count % 10) {
        case (11...14, _): unit = "объектов"
        case (_, 1): unit = "объект"
        case (_, 2...4): unit = "объекта"
        default: unit = "объектов"
        }
        return count.formatted() + " " + L(count == 1 ? "item" : "items", unit)
    }
}

/// Requests a few preselected local candidates in series. Cloud-only assets
/// should not leave an entire memory blank when other photos are available.
private struct MemoryArtwork: View {
    let candidates: [MediaItem]
    @Environment(\.displayScale) private var scale
    @StateObject private var loader = MemoryCoverLoader()

    var body: some View {
        GeometryReader { proxy in
            let pixels = CGSize(width: proxy.size.width * scale, height: proxy.size.height * scale)
            ZStack {
                if let image = loader.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                } else if loader.unavailable {
                    Image(systemName: "photo")
                        .font(.title)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .clipped()
            .onAppear { loader.start(candidates, pixels: pixels) }
            .onChange(of: pixels) { _, next in loader.start(candidates, pixels: next) }
            .onDisappear { loader.stop() }
        }
        .accessibilityHidden(true)
    }
}

@MainActor
private final class MemoryCoverLoader: ObservableObject {
    @Published private(set) var image: UIImage?
    @Published private(set) var unavailable = false
    private var ticket: ImageTicket?
    private var version = 0

    func start(_ candidates: [MediaItem], pixels: CGSize) {
        guard pixels.width > 1, pixels.height > 1 else { return }
        version += 1
        ticket?.cancel()
        unavailable = false
        read(candidates[...], pixels: pixels, token: version)
    }

    private func read(_ remaining: ArraySlice<MediaItem>, pixels: CGSize, token: Int) {
        guard let next = remaining.first else {
            unavailable = true
            return
        }
        ticket = ImagePipeline.shared.request(next, pixels: pixels, mode: .thumbnail) { [weak self] image in
            guard let self, token == self.version else { return }
            self.ticket = nil
            if let image { self.image = image }
            else { self.read(remaining.dropFirst(), pixels: pixels, token: token) }
        }
    }

    func stop() {
        version += 1
        ticket?.cancel()
        ticket = nil
        image = nil
        unavailable = false
    }
}
