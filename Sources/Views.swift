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
        Text(tag.rawValue)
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
                .help(on ? "已勾选，会被删除。点一下取消" : "点一下勾选删除")
                if let g = group, g.bestID != id {
                    HStack {
                        Spacer()
                        Button { model.setKeeper(id, in: g) } label: {
                            Label("设为保留", systemImage: "star")
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("保留这一张，同组其余照片勾选删除")
                        .padding(6)
                    }
                    .frame(width: 170)
                }
            }
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(isFocused ? Color.accentColor : Color.clear, lineWidth: 3))
            WrapLayout {
                ForEach(v?.tags ?? [], id: \.self) { TagChip(tag: $0, muted: v?.suggestion == .review) }
            }
            .frame(width: 176, alignment: .leading)
            Text(meta).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 176)
        .id(id)
        .contextMenu {
            Button(on ? "不删除" : "勾选删除") { model.toggle(id) }
            if let g = group, g.bestID != id { Button("设为保留") { model.setKeeper(id, in: g) } }
            Button("预览（空格）") { model.focused = id; model.previewID = id }
        }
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
            HStack(spacing: 12) {
                Button { model.toggle(id) } label: {
                    HStack(spacing: 6) {
                        TickCircle(on: model.selected.contains(id))
                        Text(model.selected.contains(id) ? "已勾选删除" : "勾选删除")
                    }
                }
                .buttonStyle(.plain)
                Text(pos).foregroundStyle(.secondary).font(.callout.monospacedDigit())
                Spacer()
                Text("空格或 Esc 关闭，← → 切换，X 勾选，K 设为保留").font(.callout).foregroundStyle(.secondary)
                Button("‹") { model.step(-1) }
                Button("›") { model.step(1) }
                Button("关闭") { model.previewID = nil }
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
        let ticked = group.members.filter { model.selected.contains($0) }
        let bytes = ticked.reduce(Int64(0)) { $0 + (model.features[$1]?.fileSize ?? 0) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(group.members.count) 张").font(.headline)
                if !ticked.isEmpty {
                    Text("勾选 \(ticked.count) 张，约 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
                        .foregroundStyle(.secondary)
                }
                if let d = model.features[group.bestID]?.date {
                    Text(d.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
                if !group.confident {
                    Text("需要你挑").font(.caption.weight(.semibold)).foregroundStyle(Color.orange)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
                        .help(Tag.closeCall.help)
                }
                Spacer()
                Button(group.confident ? "只留最佳" : "只留第一张") { model.setGroup(group, keepBestOnly: true) }
                Button("全部保留") { model.setGroup(group, keepBestOnly: false) }
            }
            PhotoGrid(ids: group.members, group: group)
        }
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
                    if groups.isEmpty { empty(model.uncertainGroups.isEmpty ? "没有相似照片" : "有把握的组都处理完了，看看左边“需要你挑”") }
                    ForEach(groups) { GroupCard(group: $0) }
                case .uncertain:
                    let groups = model.uncertainGroups
                    if groups.isEmpty { empty("没有需要你挑的组") }
                    if !groups.isEmpty {
                        Text("这些组里，两种挑选方法选的不一样，或者几张差别很小，所以没有预先勾选。点你想留的那张上的“设为保留”，同组其余照片会勾上；也可以“全部保留”。")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(groups) { GroupCard(group: $0) }
                case .junk(let t):
                    let ids = model.analysis.junk[t] ?? []
                    if ids.isEmpty { empty("这一类没有照片") }
                    HStack {
                        Text(t.help).foregroundStyle(.secondary)
                        Spacer()
                        if ids.isEmpty {
                            EmptyView()
                        } else if t == .idNumber {
                            Button("全部移到“已隐藏”") { model.hide(ids) }.disabled(model.busy)
                        } else {
                            Button("全选") { ids.forEach { model.selected.insert($0) } }
                            Button("全不选") { ids.forEach { model.selected.remove($0) } }
                        }
                    }
                    PhotoGrid(ids: ids)
                case .selected:
                    if model.selected.isEmpty { empty("还没有勾选照片") }
                    PhotoGrid(ids: model.selectedSorted)
                case .deleted:
                    DeletedView()
                case .batches:
                    BatchListView()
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
        return model.section != .deleted && model.section != .batches
    }

    private func empty(_ s: String) -> some View {
        Text(model.features.isEmpty ? "还没有分析。点上方“开始分析”。" : s)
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
                StatTile(title: "累计删除", value: "\(log.totalCount) 张")
                StatTile(title: "累计释放", value: ByteCountFormatter.string(fromByteCount: log.totalBytes, countStyle: .file))
                StatTile(title: "删除次数", value: "\(log.batches.count) 次")
                StatTile(title: "第一次删除", value: log.firstDate?.formatted(date: .abbreviated, time: .omitted) ?? "—")
            }
            Text("这里是“照片清理”自己记下的删除记录，只存在这台 Mac 上。删掉的照片先放在“照片”的“最近删除”里，30 天后系统才真正释放空间；在那里恢复的照片仍会算在这里。")
                .font(.callout).foregroundStyle(.secondary)
            if recent > 0 {
                HStack {
                    Text("最近 30 天删除的 \(recent) 张还在“最近删除”里，可以恢复。").font(.callout)
                    Button("打开“照片”") { PhotoLibrary.openPhotosApp() }
                }
            }
            if log.batches.isEmpty {
                Text("还没有用这个 App 删除过照片。").foregroundStyle(.secondary).padding(.vertical, 30)
            }
            ForEach(log.batches) { BatchCard(batch: $0) }
            if !log.batches.isEmpty {
                Button("清空删除记录…") { model.confirmClearLog = true }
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
                Text("\(batch.items.count) 张 · \(ByteCountFormatter.string(fromByteCount: batch.bytes, countStyle: .file))")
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
        if let d = item.takenAt { parts.append("拍摄于 " + d.formatted(date: .abbreviated, time: .shortened)) }
        if item.bytes > 0 { parts.append(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)) }
        if !item.tags.isEmpty { parts.append(item.tags.joined(separator: "、")) }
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
                Section("相似照片") {
                    Label("有把握（\(model.confidentGroups.count) 组）", systemImage: "square.on.square")
                        .help("两种挑选方法都选了同一张，而且明显更好。其余照片已预先勾选")
                        .tag(NavItem.similar)
                    Label("需要你挑（\(model.uncertainGroups.count) 组）", systemImage: "questionmark.square.dashed")
                        .help("两种方法意见不一致或差别很小，没有预先勾选")
                        .tag(NavItem.uncertain)
                }
                Section("单张规则") {
                    ForEach(model.junkSections, id: \.0) { item in
                        Label("\(item.0.rawValue)（\(item.1.count)）", systemImage: icon(item.0))
                            .foregroundStyle(item.1.isEmpty ? Color.secondary : Color.primary)
                            .help(item.0.help)
                            .tag(NavItem.junk(item.0))
                    }
                }
                if model.runningAll || !model.batchRecords.isEmpty {
                    Section("整库分批") {
                        Label(batchesTitle, systemImage: "square.stack.3d.up")
                            .tag(NavItem.batches)
                    }
                }
                Section {
                    Label("已勾选（\(model.selected.count)）", systemImage: "checkmark.square")
                        .tag(NavItem.selected)
                    Label("已删除（累计 \(model.log.totalCount) 张）", systemImage: "trash")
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
                Picker("每批", selection: $model.limitChoice) {
                    Text("每批 200 张").tag(200)
                    Text("每批 500 张").tag(500)
                    Text("每批 2000 张").tag(2000)
                    Text("一次全部").tag(0)
                }
                .frame(width: 130)
                .help("从最新的照片开始，每次分析多少张。处理完点“下一批”接着往前")
                Toggle("iCloud 小图", isOn: $model.allowICloud)
                    .help("本机没有原图的照片，让“照片”从你自己的 iCloud 取一张约 512 像素的小图来分析，不下载原片。关掉则完全不联网，这些照片会跳过。")
                Toggle("识别文字", isOn: $model.useOCR)
                if model.scanning {
                    Button { model.stop() } label: { Label("停止", systemImage: "stop.circle") }
                        .help("停止后显示已经分析的部分，结果会保存，下次接着用")
                } else {
                    Button { model.start() } label: { Label("开始分析", systemImage: "wand.and.stars") }
                        .help("从最新的照片开始分析一批。分析过的照片会记住结果，下次只分析新的或改过的照片")
                    Button { model.nextBatch() } label: { Label("下一批", systemImage: "forward") }
                        .disabled(!model.canGoNext)
                        .help("按同样的张数分析更早的下一批")
                    Button { model.runWholeLibrary() } label: { Label("整库分批分析", systemImage: "square.stack.3d.up") }
                        .help("在后台把整个图库一批一批分析完，可能要几十分钟到几小时。分析时 Mac 不会自动睡眠；中途停止或关掉 App，下次会接着用已经分析的结果")
                }
            }
        }
        .sheet(isPresented: Binding(get: { model.previewID != nil }, set: { if !$0 { model.previewID = nil } })) {
            if let id = model.previewID { PreviewSheet(id: id).environmentObject(model) }
        }
        .onAppear { model.installKeyMonitor() }
        .alert("清空删除记录？", isPresented: $model.confirmClearLog) {
            Button("清空", role: .destructive) { model.clearLog() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只清空这个 App 里的统计和缩略图，不影响“照片”里的任何照片。")
        }
        .alert("删除 \(model.selected.count) 张照片？", isPresented: $model.confirmDelete) {
            Button("删除", role: .destructive) { model.deleteSelected() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(confirmText)
        }
        .alert(model.message ?? "", isPresented: Binding(get: { model.message != nil },
                                                         set: { if !$0 { model.message = nil; model.messageOffersPhotos = false } })) {
            if model.messageOffersPhotos {
                Button("打开“照片”") { PhotoLibrary.openPhotosApp(); model.message = nil; model.messageOffersPhotos = false }
            }
            Button("好") { model.message = nil; model.messageOffersPhotos = false }
        }
    }

    private var confirmText: String {
        var s = "约 \(ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file))：\(model.selectedBreakdown)。"
        s += "如果这台 Mac 开着 iCloud 照片，删除会同步到你所有登录同一 Apple 账户的设备（iPhone、iPad 等）。"
        if model.selected.count > 300 { s += "数量较多，建议先在左边“已勾选”里过一遍。" }
        if model.selectedProtected > 0 { s += "其中 \(model.selectedProtected) 张是收藏、编辑过或已隐藏的照片。" }
        if model.selectedInAlbum > 0 { s += "其中 \(model.selectedInAlbum) 张在你的某个相册里，删除后也会从相册里消失。" }
        s += "macOS 还会再确认一次。删掉的照片在“照片”的“最近删除”里保留 30 天，可以恢复。"
        return s
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.scanning { ProgressView(value: model.progress) }
            if model.limitedAccess {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(Color.orange)
                    Text("你只允许“照片清理”访问部分照片，其余照片不会被分析。").font(.callout)
                    Button("打开系统设置") { PhotoLibrary.openPrivacySettings() }
                }
            }
            if !model.batchLabel.isEmpty && !model.runningAll {
                HStack(spacing: 10) {
                    Text(model.batchLabel).font(.callout)
                    if model.currentBatch == nil && model.remainingAfterBatch > 0 {
                        Text("后面还有 \(model.remainingAfterBatch) 张").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.currentBatch != nil {
                        Button("这一批看完了，下一批") { model.finishBatch() }.disabled(model.scanning)
                            .help("把这一批标成“已处理”，打开下一批还没看的")
                    } else {
                        Button("下一批") { model.nextBatch() }.disabled(!model.canGoNext)
                    }
                }
            }
            HStack(spacing: 18) {
                if model.grouping { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                HStack(spacing: 6) {
                    Text("相似要求").font(.callout)
                    Text("严格").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $model.distance, in: 0.2...1.0, step: 0.05).frame(width: 100)
                    Text("宽松").font(.caption).foregroundStyle(.secondary)
                }
                .help("两张照片要多像才算一组。往“严格”拉，只有几乎一样的才分到一组；往“宽松”拉，同一场景换了角度或表情也算一组")
                HStack(spacing: 6) {
                    Text("连拍间隔").font(.callout)
                    Slider(value: $model.windowMinutes, in: 1...30, step: 1).frame(width: 90)
                    Text("\(Int(model.windowMinutes)) 分钟").font(.callout.monospacedDigit())
                }
                .help("相邻两张照片间隔不超过这么久，才会互相比较。间隔更长就当成另一次拍摄")
            }
            HStack {
                Text("已勾选 \(model.selected.count) 张，约 \(ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file))")
                    .font(.callout)
                Spacer()
                Button("全部取消") { model.selected = [] }.disabled(model.selected.isEmpty)
                Button(role: .destructive) { model.confirmDelete = true } label: {
                    Text("删除勾选的 \(model.selected.count) 张")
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
        return model.runningAll ? "正在分析（\(n) 批）" : "全部批次（\(done) / \(n) 已处理）"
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
                StatTile(title: "批次", value: "\(recs.count) 批")
                StatTile(title: "已处理", value: "\(recs.filter { $0.state == .reviewed }.count) 批")
                StatTile(title: "建议删除", value: "\(recs.reduce(0) { $0 + $1.suggested }) 张")
                StatTile(title: "可释放约", value: ByteCountFormatter.string(fromByteCount: recs.reduce(Int64(0)) { $0 + $1.suggestedBytes }, countStyle: .file))
            }
            HStack {
                if let made = model.runMade {
                    Text("每批约 \(model.runSize) 张，\(made.formatted(date: .abbreviated, time: .shortened)) 开始分析。“建议删除”只算有把握的组和单张规则。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("清除分批记录") { model.clearRun() }.disabled(model.scanning)
                    .help("只清除这个列表，分析结果仍然保存，照片不受影响")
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
                    Text("第 \(rec.number) 批").font(.headline)
                    Text(dates).foregroundStyle(.secondary)
                    stateChip
                }
                Text(summary).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if rec.state == .reviewed {
                Button("标回未处理") { model.markReviewed(rec.number, false) }
            } else if rec.state == .ready {
                Button("标为已处理") { model.markReviewed(rec.number) }
            }
            Button("打开") { model.openBatch(rec.number) }
                .disabled(model.scanning || rec.state == .waiting || rec.state == .working)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private var dates: String {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
        let a = rec.oldest.map { f.string(from: $0) } ?? "?"
        let b = rec.newest.map { f.string(from: $0) } ?? "?"
        return "\(a) 至 \(b) · \(rec.count) 张"
    }

    private var summary: String {
        switch rec.state {
        case .waiting: return "等待分析"
        case .working: return "正在分析……"
        default:
            let size = ByteCountFormatter.string(fromByteCount: rec.suggestedBytes, countStyle: .file)
            var s = "\(rec.groups) 组相似（\(rec.needsPick) 组需要你挑）· 建议删除 \(rec.suggested) 张，约 \(size) · 单张规则 \(rec.junk) 张"
            if rec.state == .stopped { s = "分析到一半停止了，结果不完整。" + s }
            return s
        }
    }

    private var stateChip: some View {
        let (text, color): (String, Color) = {
            switch rec.state {
            case .waiting: return ("等待", .secondary)
            case .working: return ("分析中", .blue)
            case .ready: return ("待处理", .orange)
            case .reviewed: return ("已处理", .green)
            case .stopped: return ("未完成", .red)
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
            Text("清理相似照片和没用的截图").font(.title2.weight(.semibold))
            Text("所有分析都在这台 Mac 上完成，照片不会上传。没有你的确认，任何照片都不会被删除。")
                .foregroundStyle(.secondary)
            if model.authorized == false {
                VStack(alignment: .leading, spacing: 8) {
                    Text("还没有访问“照片”的权限。").font(.headline)
                    Text("在 系统设置 → 隐私与安全性 → 照片 里给“照片清理”选“完全访问”，然后回来点“开始分析”。")
                    Button("打开系统设置") { PhotoLibrary.openPrivacySettings() }
                }
                .padding(12)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            VStack(alignment: .leading, spacing: 10) {
                step(1, "在上方选每批分析多少张。从最新的照片开始，处理完一批再点“下一批”。")
                step(2, "点“开始分析”。第一次比较慢，之后只分析新的或改过的照片。想一次跑完整个图库，用“整库分批分析”，跑完再逐批查看。")
                step(3, "看“有把握”和“需要你挑”两个列表。左上角的圆圈勾选要删的照片，或者在想留的那张上点“设为保留”。")
                step(4, "点底部的删除。删掉的照片在“照片”的“最近删除”里保留 30 天。")
            }
            Text("快捷键：空格预览，← → 切换，X 勾选或取消，K 设为保留，⌘⌫ 删除勾选的照片。")
                .font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("开始分析") { model.start() }
                    .buttonStyle(.borderedProminent)
                if model.canGoNext {
                    Button("从上次停下的地方继续") { model.nextBatch() }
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
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}
