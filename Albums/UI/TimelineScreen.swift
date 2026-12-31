import SwiftUI

/// All four scales are views of the same source. The nearest visible asset
/// carries the reading position across changes in scale, even in a long archive.
struct TimelineScreen: View {
    let index: TimelineIndex
    let isFolder: Bool
    @ObservedObject var personal: PersonalAlbums
    var importSelection: (([MediaItem]) -> Void)?
    var openPeriod: ((String) -> Void)? = nil

    var onModal: ((Bool) -> Void)? = nil

    @AppStorage("gridDensity") private var density = 3
    @State private var scale = TimelineIndex.Scale.all
    @State private var positions: [TimelineIndex.Scale: String] = [:]
    @State private var focusedID: String?
    @State private var choosingDate = false
    @State private var pendingJump: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if index.all.items.isEmpty {
                ContentUnavailableView(L("No photos or videos", "Нет фотографий и видео"),
                                       systemImage: "photo.on.rectangle")
            } else {
                VStack(spacing: 0) {
                    controls
                    if scale == .all {
                        MediaGrid(items: index.all.items, density: $density, oldestFirst: false,
                                  initialItemID: positions[.all], onAnchor: rememberGridAnchor, onViewing: onModal)
                            .id(index.revision)
                            .ignoresSafeArea(.container, edges: .bottom)
                    } else {
                        periods(scale).id(scale)
                    }
                }
            }
        }
        .navigationTitle(L("Library", "Медиатека"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !index.all.items.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        pendingJump = nil
                        onModal?(true)
                        choosingDate = true
                    } label: {
                        Label(L("Go to date", "Перейти к дате"), systemImage: "calendar")
                    }
                    .accessibilityIdentifier("timeline.calendar")
                }
                if scale == .all {
                    ToolbarItem(placement: .topBarTrailing) {
                        OrganizeButton(album: index.all, personal: personal, importSelection: importSelection, onSelecting: onModal)
                    }
                }
            }
        }
        .sheet(isPresented: $choosingDate, onDismiss: finishDateChoice) {
            TimelineDateChooser(index: index, offset: anchorOffset, scale: scale) { id in
                pendingJump = id
                choosingDate = false
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 7) {
            if typeSize >= .xxLarge {
                scalePicker.pickerStyle(.menu)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                scalePicker.pickerStyle(.segmented)
            }
            if isFolder {
                Text(L("Grouped by file date", "По дате файла"))
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, Style.page)
        .padding(.top, 6)
        .padding(.bottom, Style.gap)
    }

    private var scalePicker: some View {
        Picker(L("Group by", "Группировка"), selection: Binding(
            get: { scale },
            set: { next in changeScale(to: next, offset: anchorOffset) }
        )) {
            ForEach(TimelineIndex.Scale.allCases, id: \.self) { value in
                Text(value.name).tag(value)
            }
        }
        .accessibilityIdentifier("timeline.scale")
    }

    private var anchorOffset: Int {
        let focused = index.offset(itemID: focusedID)
        if scale == .all { return focused ?? 0 }
        guard let period = index.period(id: positions[scale]) else { return focused ?? 0 }
        if let focused, period.range.contains(focused) { return focused }
        return period.range.lowerBound
    }

    private func rememberGridAnchor(_ id: String) {
        guard scale == .all, index.offset(itemID: id) != nil else { return }
        positions[.all] = id
        focusedID = id
    }

    private func changeScale(to next: TimelineIndex.Scale, offset: Int) {
        guard index.all.items.indices.contains(offset) else { return }
        let itemID = index.all.items[offset].id
        focusedID = itemID
        positions[next] = next == .all ? itemID : index.containing(offset, at: next)?.id
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { scale = next }
    }

    private func finishDateChoice() {
        defer { pendingJump = nil; onModal?(false) }
        guard let period = index.period(id: pendingJump) else { return }
        if let openPeriod { openPeriod(period.id) }
        else { changeScale(to: period.scale, offset: period.range.lowerBound) }
    }

    private func periods(_ level: TimelineIndex.Scale) -> some View {
        let minimum: CGFloat = level == .years ? 334 : 148
        let single = level == .days || typeSize.isAccessibilitySize
        let columns = [GridItem(single ? .flexible() : .adaptive(minimum: minimum),
                                spacing: Style.gap, alignment: .top)]
        let groups = index.periods(at: level)
        return ScrollView {
            LazyVGrid(columns: columns, alignment: .leading, spacing: level == .days ? 0 : 20) {
                ForEach(groups) { period in
                    NavigationLink(value: period.id) {
                        TimelineTile(group: period, items: index.all.items)
                    }
                    .buttonStyle(CoverButtonStyle())
                    .accessibilityIdentifier(period.id)
                    .contextMenu {
                        ForEach(TimelineIndex.Scale.allCases, id: \.self) { destination in
                            if destination != level {
                                Button(destination.name) {
                                    changeScale(to: destination, offset: period.range.lowerBound)
                                }
                            }
                        }
                    }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, Style.page)
            .padding(.bottom, 28)
        }
        .scrollPosition(id: Binding<String?>(
            get: { positions[level] },
            set: { value in
                if scale == level, let value, positions[level] != value { positions[level] = value }
            }
        ), anchor: .top)
    }
}

private struct TimelineTile: View {
    let group: TimelineIndex.Period
    let items: [MediaItem]
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            switch group.scale {
            case .years: yearCover
            case .months: monthCover
            case .days: dayRow
            case .all: EmptyView()
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: group.title))
        .accessibilityValue(Text(count))
    }

    private var count: String {
        L("Items · ", "Объектов · ") + group.range.count.formatted()
    }

    private var yearCover: some View {
        VStack(alignment: .leading, spacing: 9) {
            Color.clear
                .aspectRatio(1.55, contentMode: .fit)
                .overlay {
                    HStack(spacing: 2) {
                        photo(group.lead)
                        if let second = group.second {
                            if let third = group.third {
                                VStack(spacing: 2) {
                                    photo(second)
                                    photo(third)
                                }.aspectRatio(0.5, contentMode: .fit)
                            } else { photo(second) }
                        }
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    if !typeSize.isAccessibilitySize {
                        ZStack(alignment: .bottomLeading) {
                            LinearGradient(colors: [.clear, .black.opacity(0.74)],
                                           startPoint: UnitPoint(x: 0.5, y: 0.28), endPoint: .bottom)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: group.title).font(.largeTitle.bold())
                                Text(count).font(.subheadline.weight(.medium))
                            }
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.24), radius: 3, y: 1)
                            .padding(Style.page)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Style.card, style: .continuous))
            if typeSize.isAccessibilitySize { caption }
        }
    }

    private var monthCover: some View {
        VStack(alignment: .leading, spacing: 9) {
            Color.clear.aspectRatio(1, contentMode: .fit)
                .overlay { photo(group.lead) }
                .clipShape(RoundedRectangle(cornerRadius: Style.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Style.card, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                }
            caption
        }
    }

    private var dayRow: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                photo(group.lead)
                    .frame(width: 78, height: 78)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                caption
                Image(systemName: "chevron.forward")
                    .font(.footnote.bold()).foregroundStyle(.tertiary)
            }
            .padding(.vertical, Style.gap)
            Divider().padding(.leading, 92)
        }
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: group.title).font(.headline)
                .foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            Text(count).font(.subheadline).monospacedDigit()
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func photo(_ offset: Int) -> some View {
        GeometryReader { proxy in
            let edge = max(proxy.size.width, proxy.size.height)
            let item = items[offset]
            Cover(item: item).id(item.id)
                .frame(width: edge, height: edge)
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
        }
        .clipped()
    }
}

/// Every choice resolves to existing photographs, including in sparse archives.
/// The date sheet only offers months in the chosen year and days in that month.
private struct TimelineDateChooser: View {
    let index: TimelineIndex
    let open: (String) -> Void
    @State private var yearID: String
    @State private var monthID: String
    @State private var dayID: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    init(index: TimelineIndex, offset: Int, scale: TimelineIndex.Scale, open: @escaping (String) -> Void) {
        self.index = index
        self.open = open
        let year = index.containing(offset, at: .years)
        let month = index.containing(offset, at: .months)
        let day = index.containing(offset, at: .days)
        let includeMonth = scale != .years && year?.start != nil
        let includeDay = includeMonth && (scale == .days || scale == .all)
        _yearID = State(initialValue: year?.id ?? "")
        _monthID = State(initialValue: includeMonth ? month?.id ?? "" : "")
        _dayID = State(initialValue: includeDay ? day?.id ?? "" : "")
    }

    var body: some View {
        let year = index.period(id: yearID)
        let month = index.period(id: monthID)
        let selection = index.period(id: dayID) ?? month ?? year
        VStack(spacing: 0) {
            HStack {
                Text(L("Go to date", "Перейти к дате")).font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    Label(L("Close", "Закрыть"), systemImage: "xmark")
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
            }.padding(.horizontal, Style.page).padding(.top, 18)
            Form {
                Section {
                    Picker(L("Year", "Год"), selection: Binding(get: { yearID }, set: { value in
                        guard value != yearID else { return }
                        yearID = value
                        monthID = ""
                        dayID = ""
                    })) {
                        ForEach(index.years) { row in Text(verbatim: row.title).tag(row.id) }
                    }
                    if let year, year.start != nil {
                        Picker(L("Month", "Месяц"), selection: Binding(get: { monthID }, set: { value in
                            guard value != monthID else { return }
                            monthID = value
                            dayID = ""
                        })) {
                            Text(L("Whole year", "Весь год")).tag("")
                            ForEach(index.children(of: year)) { row in Text(verbatim: row.title).tag(row.id) }
                        }
                    }
                    if let month {
                        Picker(L("Day", "День"), selection: $dayID) {
                            Text(L("Whole month", "Весь месяц")).tag("")
                            ForEach(index.children(of: month)) { row in Text(verbatim: row.title).tag(row.id) }
                        }
                    }
                } footer: {
                    Text(L("Only dates with photos or videos are shown.",
                           "Показаны только даты с фотографиями или видео."))
                }
            }
            .pickerStyle(.menu)
            .scrollContentBackground(.hidden)
            if let selection {
                Button { open(selection.id) } label: {
                    Text(L("Open · ", "Открыть · ") + selection.range.count.formatted())
                }
                .buttonStyle(SourceButtonStyle())
                .padding(.horizontal, Style.page)
                .padding(.bottom, 16)
            }
        }
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
