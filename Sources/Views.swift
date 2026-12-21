import AppKit
import Photos
import SwiftUI

// MARK: - Colours for the tag dictionary

extension TagKind {
    var color: Color {
        switch self {
        case .keep: return .green
        case .protect: return .blue
        case .delete: return .red
        case .review: return .orange
        case .sensitive: return .purple
        }
    }
}

struct TagChip: View {
    let tag: Tag
    /// true when the photo is not ticked (it waits for you): reasons are shown in orange, not solid red
    var muted = false
    var body: some View {
        let solid = tag.kind == .delete && !muted
        let color = (tag.kind == .delete && muted) ? Color.orange : tag.kind.color
        Text(tag.label)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(solid ? Color.white : color)
            .background(solid ? color : color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
            .help(tag.help)
    }
}

/// Wraps chips onto several lines.
struct WrapLayout: Layout {
    var spacing: CGFloat = 4
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 200
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0 && x + s.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = b.minX, y = b.minY, rowH: CGFloat = 0
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > b.minX && x + s.width > b.maxX { x = b.minX; y += rowH + spacing; rowH = 0 }
            v.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
            x += s.width + spacing; rowH = max(rowH, s.height)
        }
    }
}

// MARK: - View state without @State
// The Command Line Tools ship without the SwiftUI macro plugin that @State needs in this SDK,
// so view-local state lives in small ObservableObjects held by @StateObject (a property wrapper).

final class ImageBox: ObservableObject {
    @Published var image: NSImage?
    var request: PHImageRequestID?
}

// MARK: - Thumbnails

final class ThumbCache {
    static let shared = ThumbCache()
    let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 1500          // bounded memory with tens of thousands of photos
        return c
    }()
    let manager = PHCachingImageManager()
}

struct Thumb: View {
    @EnvironmentObject var model: AppModel
    let id: String
    var side: CGFloat = 340
    var fit = false                       // true: whole photo (preview); false: fill the tile
    @StateObject private var box = ImageBox()

    var body: some View {
        ZStack {
            Rectangle().fill(Color.gray.opacity(0.15))
            if let image = box.image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: fit ? .fit : .fill)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .onAppear(perform: load)
        .onDisappear {
            // scrolled away: stop loading it, so fast scrolling through a big library stays smooth
            if let r = box.request { ThumbCache.shared.manager.cancelImageRequest(r); box.request = nil }
        }
    }

    private func load() {
        let key = "\(id)#\(Int(side))" as NSString
        if let img = ThumbCache.shared.cache.object(forKey: key) { box.image = img; return }
        guard let a = model.asset(id) else { return }
        let box = self.box
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.isNetworkAccessAllowed = model.allowICloud
        box.request = ThumbCache.shared.manager.requestImage(for: a, targetSize: CGSize(width: side, height: side),
                                                             contentMode: .aspectFill, options: o) { img, info in
            guard let img else { return }
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
            DispatchQueue.main.async {
                if !degraded { ThumbCache.shared.cache.setObject(img, forKey: key); box.request = nil }
                box.image = img
            }
        }
    }
}

// MARK: - One photo

/// The round tick in the top-left corner. It is the only control that marks a photo for deletion.
struct TickCircle: View {
    let on: Bool
    var body: some View {
        ZStack {
            Circle().fill(on ? Color.red : Color.black.opacity(0.28))
            Circle().stroke(Color.white, lineWidth: 2)
            if on {
                Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy)).foregroundStyle(Color.white)
            }
        }
        .frame(width: 22, height: 22)
        .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
    }
}

struct PhotoCell: View {
    @EnvironmentObject var model: AppModel
    let id: String
    var group: SimilarGroup? = nil

    var body: some View {
        let v = model.verdict(id)
        let on = model.selected.contains(id)
        let isFocused = model.focused == id
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                Thumb(id: id)
                    .frame(width: 170, height: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .stroke(on ? Color.red : (v?.suggestion == .keep ? Color.green : Color.clear), lineWidth: 3))
                    .opacity(on ? 0.7 : 1)
                    .contentShape(Rectangle())
                    // a click only selects the photo for review; double-click or Space opens the preview
                    .onTapGesture(count: 2) { model.focused = id; model.previewID = id }
                    .simultaneousGesture(TapGesture().onEnded { model.focused = id })
                Button { model.toggle(id) } label: {
                    TickCircle(on: on).padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(on ? L("Ticked, will be deleted. Click to untick") : L("Click to tick for deletion"))
                .accessibilityLabel(on ? L("Ticked for deletion") : L("Tick for deletion"))
                if let g = group, g.bestID != id {
                    HStack {
                        Spacer()
                        Button { model.setKeeper(id, in: g) } label: {
                            Label("Keep this one", systemImage: "star")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Keep this photo and tick the rest of its group")
                        .padding(6)
                    }
                    .frame(width: 170)
                }
            }
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(isFocused ? Color.accentColor : Color.clear, lineWidth: 3))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityText)
            WrapLayout {
                ForEach(v?.tags ?? [], id: \.self) { TagChip(tag: $0, muted: v?.suggestion == .review) }
            }
            .frame(width: 176, alignment: .leading)
            Text(meta).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 176)
        .id(id)
        .contextMenu {
            Button(on ? L("Don’t delete") : L("Tick for deletion")) { model.toggle(id) }
            if let g = group, g.bestID != id { Button("Keep this one") { model.setKeeper(id, in: g) } }
            Button("Preview (Space)") { model.focused = id; model.previewID = id }
        }
    }

    /// What VoiceOver reads for the photo: its tags and when it was taken.
    private var accessibilityText: String {
        var parts = (model.verdict(id)?.tags ?? []).map { $0.label }
        if !meta.isEmpty { parts.append(meta) }
        return parts.isEmpty ? L("Photo") : parts.joined(separator: L(", "))
    }

    private var meta: String {
        guard let f = model.features[id] else { return "" }
        var parts: [String] = []
        if let d = f.date { parts.append(d.formatted(date: .numeric, time: .shortened)) }
        if f.fileSize > 0 { parts.append(ByteCountFormatter.string(fromByteCount: f.fileSize, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }
}

/// Quick Look style preview. Space or Esc closes it, ← / → move to the previous or next photo.
struct PreviewSheet: View {
    @EnvironmentObject var model: AppModel
    let id: String

    var body: some View {
        let ids = model.visibleIDs
        let pos = ids.firstIndex(of: id).map { "\($0 + 1) / \(ids.count)" } ?? ""
        VStack(alignment: .leading, spacing: 10) {
            Thumb(id: id, side: 1600, fit: true)
                .id(id)
                .frame(minWidth: 720, idealWidth: 980, maxWidth: .infinity, minHeight: 520, idealHeight: 700, maxHeight: .infinity)
                .clipped()
            WrapLayout {
                ForEach(model.verdict(id)?.tags ?? [], id: \.self) { TagChip(tag: $0, muted: model.verdict(id)?.suggestion == .review) }
            }
            if let why = model.explanation(id) {
                Text(why).font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button { model.toggle(id) } label: {
                    HStack(spacing: 6) {
                        TickCircle(on: model.selected.contains(id))
                        Text(model.selected.contains(id) ? L("Ticked for deletion") : L("Tick for deletion"))
                    }
                }
                .buttonStyle(.plain)
                Text(pos).foregroundStyle(.secondary).font(.callout.monospacedDigit())
                Spacer()
                Text("Space or Esc closes, ← → move, X ticks, K keeps").font(.callout).foregroundStyle(.secondary)
                Button("‹") { model.step(-1) }
                Button("›") { model.step(1) }
                Button("Close") { model.previewID = nil }
            }
        }
        .padding(16)
    }
}

// MARK: - Lists

struct PhotoGrid: View {
    let ids: [String]
    var group: SimilarGroup? = nil
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 176), spacing: 12, alignment: .top)],
                  alignment: .leading, spacing: 14) {
            ForEach(ids, id: \.self) { PhotoCell(id: $0, group: group) }
        }
    }
}

struct GroupCard: View {
    @EnvironmentObject var model: AppModel
    let group: SimilarGroup

    var body: some View {
        let reviewed = model.isReviewed(group)
        let ticked = group.members.filter { model.selected.contains($0) }
        let bytes = ticked.reduce(Int64(0)) { $0 + (model.features[$1]?.fileSize ?? 0) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(LF("%ld photos", group.members.count)).font(.headline)
                if !ticked.isEmpty {
                    Text(LF("%ld ticked, about %@", ticked.count, ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))
                        .foregroundStyle(.secondary)
                }
                if let d = model.features[group.bestID]?.date {
                    Text(d.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
                if !group.confident {
                    Text(Tag.closeCall.label).font(.caption.weight(.semibold)).foregroundStyle(Color.orange)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .help(Tag.closeCall.help)
                }
                Spacer()
                if !reviewed {
                    Button(group.confident ? L("Keep best only") : L("Keep first only")) { model.setGroup(group, keepBestOnly: true) }
                    Button("Keep all") { model.setGroup(group, keepBestOnly: false) }
                }
                Button(reviewed ? L("Expand") : L("Done looking")) { model.toggleReviewed(group) }
                    .help(reviewed ? L("Expand this group again") : L("Collapse this group; ticks stay as they are"))
            }
            if !reviewed { PhotoGrid(ids: group.members, group: group) }
        }
        .opacity(reviewed ? 0.6 : 1)
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DetailView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if showWelcome {
                    WelcomeView()
                } else {
                switch model.section ?? .similar {
                case .similar:
                    let groups = model.confidentGroups
                    if groups.isEmpty { empty(model.uncertainGroups.isEmpty ? "No similar photos" : "All confident groups are done; see “Needs your pick” on the left") }
                    ForEach(groups) { GroupCard(group: $0) }
                case .uncertain:
                    let groups = model.uncertainGroups
                    if groups.isEmpty { empty("No groups need your pick") }
                    if !groups.isEmpty {
                        Text("In these groups the two ranking methods picked different photos, or the photos are too close to call, so nothing is ticked. Press “Keep this one” on the photo you want and the rest of the group is ticked, or press “Keep all”.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(groups) { GroupCard(group: $0) }
                case .junk(let t):
                    let ids = model.junkIDs(t)
                    if ids.isEmpty { empty(model.junkAgeDays > 0 ? "No photos of this kind in this time range" : "No photos of this kind") }
                    HStack {
                        Text(t.help).foregroundStyle(.secondary)
                        Spacer()
                        Picker("Age", selection: $model.junkAgeDays) {
                            Text("All").tag(0)
                            Text("Older than 30 days").tag(30)
                            Text("Older than 90 days").tag(90)
                            Text("Older than a year").tag(365)
                        }
                        .frame(width: 150)
                        .help("Show only photos taken before this range. Old screenshots can usually go as a whole")
                        if ids.isEmpty {
                            EmptyView()
                        } else if t == .idNumber {
                            Button("Move all to Hidden") { model.hide(ids) }.disabled(model.busy)
                        } else {
                            Button("Tick all") { ids.forEach { model.selected.insert($0) } }
                            Button("Untick all") { ids.forEach { model.selected.remove($0) } }
                        }
                    }
                    PhotoGrid(ids: ids)
                case .selected:
                    if model.selected.isEmpty { empty("No photos ticked yet") }
                    PhotoGrid(ids: model.selectedSorted)
                case .deleted:
                    DeletedView()
                case .batches:
                    BatchListView()
                case .videos:
                    VideosView()
                }
                }
            }
            .padding(16)
        }
        .onChange(of: model.focused) { _, id in
            if let id { withAnimation { proxy.scrollTo(id) } }
        }
        }
    }

    /// Nothing analysed yet, or no access: show how the app works instead of an empty list.
    private var showWelcome: Bool {
        guard model.features.isEmpty, !model.scanning else { return false }
        return model.section != .deleted && model.section != .batches && model.section != .videos
    }

    private func empty(_ s: String) -> some View {
        Text(model.features.isEmpty ? L("Not analysed yet. Press “Start” above.") : L(s))
            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(40)
    }
}

// MARK: - Deletion record

struct StatTile: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(minWidth: 150, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}

struct DeletedView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let log = model.log
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                StatTile(title: L("Deleted in total"), value: LF("%ld photos", log.totalCount))
                StatTile(title: L("Space freed"), value: ByteCountFormatter.string(fromByteCount: log.totalBytes, countStyle: .file))
                StatTile(title: L("Deletions"), value: LF("%ld times", log.batches.count))
                StatTile(title: L("First deletion"), value: log.firstDate?.formatted(date: .abbreviated, time: .omitted) ?? "—")
            }
            Text("PhotoCleaner keeps this record itself, only on this Mac. Deleted photos first go to Recently Deleted in Photos and the space is freed after 30 days; photos restored from there still count here.")
                .font(.callout).foregroundStyle(.secondary)
            if recent > 0 {
                HStack {
                    Text(LF("%ld items deleted in the last 30 days are still in Recently Deleted and can be restored.", recent)).font(.callout)
                    Button("Open Photos") { PhotoLibrary.openPhotosApp() }
                }
            }
            if log.batches.isEmpty {
                Text("Nothing has been deleted with this app yet.").foregroundStyle(.secondary).padding(.vertical, 30)
            }
            ForEach(log.batches) { BatchCard(batch: $0) }
            if !log.batches.isEmpty {
                Button("Clear the deletion record…") { model.confirmClearLog = true }
            }
        }
    }
}

extension DeletedView {
    /// Photos deleted in the last 30 days: still in Recently Deleted, unless you emptied it.
    var recent: Int {
        let since = Date().addingTimeInterval(-30 * 86_400)
        return model.log.batches.filter { $0.at > since }.reduce(0) { $0 + $1.items.count }
    }
}

struct BatchCard: View {
    let batch: DeletionBatch
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(batch.at.formatted(date: .abbreviated, time: .shortened)).font(.headline)
                Text(LF("%ld items · %@", batch.items.count, ByteCountFormatter.string(fromByteCount: batch.bytes, countStyle: .file)))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 96, maximum: 96), spacing: 8, alignment: .top)],
                      alignment: .leading, spacing: 8) {
                ForEach(batch.items) { DeletedThumb(item: $0) }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct DeletedThumb: View {
    let item: DeletedItem
    @StateObject private var box = ImageBox()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ZStack {
                Rectangle().fill(Color.gray.opacity(0.15))
                if let image = box.image {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 96, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            Text(item.tags.first ?? " ").font(.caption2).foregroundStyle(Color.red).lineLimit(1)
        }
        .frame(width: 96)
        .help(helpText)
        .onAppear(perform: load)
    }

    private var helpText: String {
        var parts: [String] = []
        if let d = item.takenAt { parts.append(LF("Taken %@", d.formatted(date: .abbreviated, time: .shortened))) }
        if item.bytes > 0 { parts.append(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) }
        if !item.tags.isEmpty { parts.append(item.tags.joined(separator: L(", "))) }
        return parts.joined(separator: " · ")
    }

    private func load() {
        guard box.image == nil, let t = item.thumb else { return }
        let url = AppFiles.thumbs.appendingPathComponent(t)
        let box = self.box
        DispatchQueue.global(qos: .utility).async {
            let img = NSImage(contentsOf: url)
            DispatchQueue.main.async { box.image = img }
        }
    }
}

// MARK: - Window

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: $model.section) {
                Section("Similar photos") {
                    Label(LF("Confident (%ld groups)", model.confidentGroups.count), systemImage: "square.on.square")
                        .help("Both ranking methods picked the same photo and it is clearly better. The rest are pre-ticked")
                        .tag(NavItem.similar)
                    Label(LF("Needs your pick (%ld groups)", model.uncertainGroups.count), systemImage: "questionmark.square.dashed")
                        .help("The two methods disagree or the photos are too close; nothing is pre-ticked")
                        .tag(NavItem.uncertain)
                }
                Section("Single-photo rules") {
                    ForEach(model.junkSections, id: \.0) { item in
                        Label(LF("%@ (%ld)", item.0.label, item.1.count), systemImage: icon(item.0))
                            .foregroundStyle(item.1.isEmpty ? Color.secondary : Color.primary)
                            .help(item.0.help)
                            .tag(NavItem.junk(item.0))
                    }
                }
                if model.runningAll || !model.batchRecords.isEmpty {
                    Section("Whole library") {
                        Label(batchesTitle, systemImage: "square.stack.3d.up")
                            .tag(NavItem.batches)
                    }
                }
                Section("Videos") {
                    Label(model.videos.isEmpty ? L("Videos (by size)") : LF("Videos (%ld)", model.videos.count), systemImage: "film")
                        .help("All videos, largest first. In a large library videos usually take the most space")
                        .tag(NavItem.videos)
                }
                Section {
                    Label(LF("Ticked (%ld)", model.selected.count), systemImage: "checkmark.square")
                        .tag(NavItem.selected)
                    Label(LF("Deleted (%ld in total)", model.log.totalCount), systemImage: "trash")
                        .tag(NavItem.deleted)
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            VStack(spacing: 0) {
                DetailView()
                Divider()
                bottomBar
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Picker("Batch size", selection: $model.limitChoice) {
                    Text("200 per batch").tag(200)
                    Text("500 per batch").tag(500)
                    Text("2,000 per batch").tag(2000)
                    Text("All at once").tag(0)
                }
                .frame(width: 130)
                .help("How many photos to analyse at a time, newest first. Press “Next batch” to go on to older ones")
                SettingsLink { Label("Settings", systemImage: "gearshape") }
                    .help("iCloud previews, text recognition and other settings (⌘,)")
                if model.scanning {
                    Button { model.stop() } label: { Label("Stop", systemImage: "stop.circle") }
                        .help("Shows what has been analysed so far; results are saved for next time")
                } else {
                    Button { model.start() } label: { Label("Start", systemImage: "wand.and.stars") }
                        .help("Analyses a batch, newest photos first. Results are remembered, so next time only new or changed photos are analysed")
                    Button { model.nextBatch() } label: { Label("Next batch", systemImage: "forward") }
                        .disabled(!model.canGoNext)
                        .help("Analyses the next, older batch of the same size")
                    Button { model.runWholeLibrary() } label: { Label("Analyse whole library", systemImage: "square.stack.3d.up") }
                        .help("Analyses the whole library batch by batch in the background, which can take tens of minutes to hours. The Mac does not go to sleep meanwhile; if you stop or quit, the next run reuses what was analysed")
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.previewID != nil }, set: { if !$0 { model.previewID = nil } })) {
            if let id = model.previewID { PreviewSheet(id: id).environmentObject(model) }
        }
        .onAppear { model.installKeyMonitor() }
        .alert("Clear the deletion record?", isPresented: $model.confirmClearLog) {
            Button("Clear", role: .destructive) { model.clearLog() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clears only this app’s totals and thumbnails. Nothing in Photos is touched.")
        }
        .alert(LF("Delete %ld items?", model.selected.count), isPresented: $model.confirmDelete) {
            Button("Delete", role: .destructive) { model.deleteSelected() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(confirmText)
        }
        .alert(model.message ?? "", isPresented: Binding(get: { model.message != nil },
                                                         set: { if !$0 { model.message = nil; model.messageOffersPhotos = false } })) {
            if model.messageOffersPhotos {
                Button("Open Photos") { PhotoLibrary.openPhotosApp(); model.message = nil; model.messageOffersPhotos = false }
            }
            Button("OK") { model.message = nil; model.messageOffersPhotos = false }
        }
    }

    private var confirmText: String {
        var s = LF("About %@: %@. ", ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file), model.selectedBreakdown)
        s += L("If iCloud Photos is on for this Mac, the deletion reaches every device signed in to the same Apple Account (iPhone, iPad and so on). ")
        if model.selected.count > 300 { s += L("That is a lot; a look through “Ticked” on the left first is worth it. ") }
        if model.selectedProtected > 0 { s += LF("%ld of them are favourites, edited or hidden. ", model.selectedProtected) }
        if model.selectedInAlbum > 0 { s += LF("%ld of them are in one of your albums and will disappear from it too. ", model.selectedInAlbum) }
        s += L("macOS asks once more. Deleted items stay in Recently Deleted in Photos for 30 days and can be restored there.")
        return s
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.scanning { ProgressView(value: model.progress) }
            if model.limitedAccess {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.orange)
                    Text("You allowed PhotoCleaner to see only some photos; the others are not analysed.").font(.callout)
                    Button("Open System Settings") { PhotoLibrary.openPrivacySettings() }
                }
            }
            if !model.batchLabel.isEmpty && !model.runningAll {
                HStack(spacing: 10) {
                    Text(model.batchLabel).font(.callout)
                    if model.currentBatch == nil && model.remainingAfterBatch > 0 {
                        Text(LF("%ld photos after this batch", model.remainingAfterBatch)).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.currentBatch != nil {
                        Button("Done with this batch, next") { model.finishBatch() }.disabled(model.scanning)
                            .help("Marks this batch as reviewed and opens the next one you have not reviewed")
                    } else {
                        Button("Next batch") { model.nextBatch() }.disabled(!model.canGoNext)
                    }
                }
            }
            HStack(spacing: 18) {
                if model.grouping { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                HStack(spacing: 6) {
                    Text("Similarity").font(.callout)
                    Text("Strict").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $model.distance, in: 0.2...1.0, step: 0.05).frame(width: 100)
                    Text("Loose").font(.caption).foregroundStyle(.secondary)
                }
                .help("How alike two photos must be to share a group. Towards “Strict” only near-identical photos group together; towards “Loose” the same scene with another angle or expression also counts")
                HStack(spacing: 6) {
                    Text("Burst gap").font(.callout)
                    Slider(value: $model.windowMinutes, in: 1...30, step: 1).frame(width: 90)
                    Text(LF("%ld min", Int(model.windowMinutes))).font(.callout.monospacedDigit())
                }
                .help("Photos are compared only when each was taken within this time of the previous one. A longer pause counts as another shoot")
            }
            HStack {
                Text(LF("%ld ticked, about %@", model.selected.count, ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file)))
                    .font(.callout)
                Spacer()
                Button("Clear ticks") { model.selected = [] }.disabled(model.selected.isEmpty)
                Button(role: .destructive) { model.confirmDelete = true } label: {
                    Text(LF("Delete %ld ticked", model.selected.count))
                }
                .buttonStyle(.borderedProminent).tint(.red)
                .disabled(model.selected.isEmpty || model.busy)
                .keyboardShortcut(.delete, modifiers: .command)
            }
        }
        .padding(12)
    }

    private var batchesTitle: String {
        let n = model.batchRecords.count
        let done = model.batchRecords.filter { $0.state == .reviewed }.count
        return model.runningAll ? LF("Analysing (%ld batches)", n) : LF("All batches (%ld of %ld reviewed)", done, n)
    }

    private func icon(_ t: Tag) -> String {
        switch t {
        case .screenshot: return "camera.viewfinder"
        case .receipt: return "doc.text"
        case .tempInfo: return "clock"
        case .textPhoto: return "text.alignleft"
        case .tooDark: return "moon"
        case .tooBright: return "sun.max"
        case .veryBlurry: return "aqi.medium"
        case .utility: return "wrench.and.screwdriver"
        case .idNumber: return "lock.shield"
        default: return "photo"
        }
    }
}

// MARK: - Whole-library batches

struct BatchListView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let recs = model.batchRecords
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                StatTile(title: L("Batches"), value: LF("%ld batches", recs.count))
                StatTile(title: L("Reviewed"), value: LF("%ld batches", recs.filter { $0.state == .reviewed }.count))
                StatTile(title: L("Suggested for deletion"), value: LF("%ld photos", recs.reduce(0) { $0 + $1.suggested }))
                StatTile(title: L("Could free about"), value: ByteCountFormatter.string(fromByteCount: recs.reduce(Int64(0)) { $0 + $1.suggestedBytes }, countStyle: .file))
            }
            HStack {
                if let made = model.runMade {
                    Text(LF("About %ld photos per batch, started %@. “Suggested for deletion” counts confident groups and single-photo rules only.", model.runSize, made.formatted(date: .abbreviated, time: .shortened)))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear batch list") { model.clearRun() }.disabled(model.scanning)
                    .help("Clears this list only; analysis results stay saved and photos are not touched")
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(recs) { BatchRow(rec: $0) }
            }
        }
    }
}

struct BatchRow: View {
    @EnvironmentObject var model: AppModel
    let rec: BatchRecord

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(LF("Batch %ld", rec.number)).font(.headline)
                    Text(dates).foregroundStyle(.secondary)
                    stateChip
                }
                Text(summary).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if rec.state == .reviewed {
                Button("Mark as not reviewed") { model.markReviewed(rec.number, false) }
            } else if rec.state == .ready {
                Button("Mark as reviewed") { model.markReviewed(rec.number) }
            }
            Button("Open") { model.openBatch(rec.number) }
                .disabled(model.scanning || rec.state == .waiting || rec.state == .working)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var dates: String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
        let a = rec.oldest.map { f.string(from: $0) } ?? "?"
        let b = rec.newest.map { f.string(from: $0) } ?? "?"
        return LF("%@ to %@ · %ld photos", a, b, rec.count)
    }

    private var summary: String {
        switch rec.state {
        case .waiting: return L("Waiting to be analysed")
        case .working: return L("Analysing…")
        default:
            let size = ByteCountFormatter.string(fromByteCount: rec.suggestedBytes, countStyle: .file)
            var s = LF("%ld similar groups (%ld need your pick) · %ld suggested for deletion, about %@ · %ld by single-photo rules", rec.groups, rec.needsPick, rec.suggested, size, rec.junk)
            if rec.state == .stopped { s = L("Stopped halfway; results are incomplete. ") + s }
            return s
        }
    }

    private var stateChip: some View {
        let (text, color): (String, Color) = {
            switch rec.state {
            case .waiting: return (L("Waiting"), .secondary)
            case .working: return (L("Analysing"), .blue)
            case .ready: return (L("To review"), .orange)
            case .reviewed: return (L("Reviewed"), .green)
            case .stopped: return (L("Incomplete"), .red)
            }
        }()
        return Text(text).font(.caption.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - First run

struct WelcomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Clean up similar photos and useless screenshots").font(.title2.weight(.semibold))
            Text("All analysis happens on this Mac; no photo is uploaded. Nothing is deleted without your confirmation.")
                .foregroundStyle(.secondary)
            if model.authorized == false {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No access to Photos yet.").font(.headline)
                    Text("In System Settings > Privacy & Security > Photos, choose “Full Access” for PhotoCleaner, then come back and press “Start”.")
                    Button("Open System Settings") { PhotoLibrary.openPrivacySettings() }
                }
                .padding(12)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 10) {
                step(1, "Choose the batch size at the top. Analysis starts with the newest photos; press “Next batch” when you are done with one.")
                step(2, "Press “Start”. The first run is slow; later runs analyse only new or changed photos. To do the whole library at once, use “Analyse whole library” and review the batches afterwards.")
                step(3, "Go through “Confident” and “Needs your pick”. Tick photos to delete with the circle in the top-left corner, or press “Keep this one” on the photo you want.")
                step(4, "Press Delete at the bottom. Deleted photos stay in Recently Deleted in Photos for 30 days.")
            }
            Text("Shortcuts: Space previews, ← → move, X ticks or unticks, K keeps a photo, ⌘⌫ deletes the ticked photos.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("Start") { model.start() }
                    .buttonStyle(.borderedProminent)
                if model.canGoNext {
                    Button("Continue where I left off") { model.nextBatch() }
                }
            }
        }
        .frame(maxWidth: 640, alignment: .leading)
        .padding(30)
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(n)").font(.callout.weight(.bold))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.accentColor.opacity(0.18)))
            Text(L(text)).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Videos

struct VideosView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let total = model.videos.reduce(Int64(0)) { $0 + $1.bytes }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                if model.loadingVideos {
                    ProgressView().controlSize(.small)
                    Text("Reading the list of videos…").foregroundStyle(.secondary)
                } else if model.videos.isEmpty {
                    Text("Videos not read yet.").foregroundStyle(.secondary)
                } else {
                    Text(LF("%ld videos, %@ in total, largest first.", model.videos.count, ByteCountFormatter.string(fromByteCount: total, countStyle: .file)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.videos.isEmpty ? L("Read videos") : L("Read again")) { model.loadVideos() }
                    .disabled(model.loadingVideos)
            }
            Text("Videos are not compared for similarity; they are listed by size so you can pick large ones. Tick with the circle in the top-left corner; Space previews.")
                .font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 176), spacing: 12, alignment: .top)],
                      alignment: .leading, spacing: 14) {
                ForEach(model.videos) { VideoCell(item: $0) }
            }
        }
        .onAppear { if model.videos.isEmpty { model.loadVideos() } }
    }
}

struct VideoCell: View {
    @EnvironmentObject var model: AppModel
    let item: PhotoLibrary.VideoItem

    var body: some View {
        let on = model.selected.contains(item.id)
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                Thumb(id: item.id)
                    .frame(width: 170, height: 130)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(on ? Color.red : Color.clear, lineWidth: 3))
                    .opacity(on ? 0.7 : 1)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { model.focused = item.id; model.previewID = item.id }
                    .simultaneousGesture(TapGesture().onEnded { model.focused = item.id })
                Button { model.toggle(item.id) } label: {
                    TickCircle(on: on).padding(6).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(on ? L("Ticked, will be deleted. Click to untick") : L("Click to tick for deletion"))
                .accessibilityLabel(on ? L("Ticked for deletion") : L("Tick for deletion"))
            }
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(model.focused == item.id ? Color.accentColor : Color.clear, lineWidth: 3))
            Text("\(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) · \(VideoCell.duration(item.duration))")
                .font(.callout.weight(.medium))
            Text(item.date?.formatted(date: .numeric, time: .shortened) ?? "")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .frame(width: 176)
        .id(item.id)
    }

    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: - Settings (⌘,)

struct SettingsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Form {
            Toggle("iCloud previews", isOn: $model.allowICloud)
            Text("For photos whose original is not on this Mac, Photos fetches a preview of about 512 pixels from your own iCloud for analysis, never the original. Turned off, the app makes no network requests and skips those photos.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Recognise text", isOn: $model.useOCR)
            Text("Finds receipts, pickup codes, ID numbers and the like. Analysis is much faster without it, but those categories are not found.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Reset similarity and burst gap") {
                model.distance = 0.5
                model.windowMinutes = 3
            }
            Divider()
            Text("Learning from your choices").font(.headline)
            Text(learningText).font(.caption).foregroundStyle(.secondary)
            Button("Forget what was learned") { model.resetPersonal() }
                .disabled(model.personal.lessons == 0)
        }
        .padding(20)
        .frame(width: 460)
    }

    private var learningText: String {
        let p = model.personal
        guard p.lessons > 0 else {
            return L("Each time you press “Keep this one” on a photo the app did not pick, it learns a little about which photos you keep. Nothing leaves this Mac.")
        }
        var s = LF("Learned from %ld of your choices.", p.lessons)
        let top = p.strongest.map { L($0) }
        if !top.isEmpty { s += " " + LF("It now weighs %@ more.", top.joined(separator: L(", "))) }
        return s
    }
}
