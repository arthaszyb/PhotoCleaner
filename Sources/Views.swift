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
    var body: some View {
        Text(tag.rawValue)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(tag.kind == .delete ? Color.white : tag.kind.color)
            .background(tag.kind == .delete ? tag.kind.color : tag.kind.color.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 4))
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
            }
            .padding(3)
            .overlay(RoundedRectangle(cornerRadius: 10)
                .stroke(isFocused ? Color.accentColor : Color.clear, lineWidth: 3))
            WrapLayout {
                ForEach(v?.tags ?? [], id: \.self) { TagChip(tag: $0) }
            }
            .frame(width: 176, alignment: .leading)
            Text(meta).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 176)
        .id(id)
        .contextMenu {
            Button(on ? "不删除" : "勾选删除") { model.toggle(id) }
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
                ForEach(model.verdict(id)?.tags ?? [], id: \.self) { TagChip(tag: $0) }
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
                Text("空格或 Esc 关闭，← → 切换").font(.callout).foregroundStyle(.secondary)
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
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 176, maximum: 176), spacing: 12, alignment: .top)],
                  alignment: .leading, spacing: 14) {
            ForEach(ids, id: \.self) { PhotoCell(id: $0) }
        }
    }
}

struct GroupCard: View {
    @EnvironmentObject var model: AppModel
    let group: SimilarGroup

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("\(group.members.count) 张").font(.headline)
                if let d = model.features[group.bestID]?.date {
                    Text(d.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                }
                Spacer()
                Button("只留最佳") { model.setGroup(group, keepBestOnly: true) }
                Button("全部保留") { model.setGroup(group, keepBestOnly: false) }
            }
            PhotoGrid(ids: group.members)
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
                switch model.section ?? .similar {
                case .similar:
                    if model.analysis.groups.isEmpty { empty("没有相似照片") }
                    ForEach(model.analysis.groups) { GroupCard(group: $0) }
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
                }
            }
            .padding(16)
        }
        .onChange(of: model.focused) { _, id in
            if let id { withAnimation { proxy.scrollTo(id) } }
        }
        }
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
                    Label("相似照片（\(model.analysis.groups.count) 组）", systemImage: "square.on.square")
                        .tag(NavItem.similar)
                }
                Section("单张规则") {
                    ForEach(model.junkSections, id: \.0) { item in
                        Label("\(item.0.rawValue)（\(item.1.count)）", systemImage: icon(item.0))
                            .foregroundStyle(item.1.isEmpty ? Color.secondary : Color.primary)
                            .help(item.0.help)
                            .tag(NavItem.junk(item.0))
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
                Picker("范围", selection: $model.limitChoice) {
                    Text("最近 200 张").tag(200)
                    Text("最近 500 张").tag(500)
                    Text("最近 2000 张").tag(2000)
                    Text("全部照片").tag(0)
                }
                .frame(width: 130)
                Toggle("iCloud 小图", isOn: $model.allowICloud)
                    .help("本机没有原图的照片，让“照片”从你自己的 iCloud 取一张约 512 像素的小图来分析，不下载原片。关掉则完全不联网，这些照片会跳过。")
                Toggle("识别文字", isOn: $model.useOCR)
                if model.scanning {
                    Button { model.stop() } label: { Label("停止", systemImage: "stop.circle") }
                        .help("停止后显示已经分析的部分，结果会保存，下次接着用")
                } else {
                    Button { model.start() } label: { Label("开始分析", systemImage: "wand.and.stars") }
                        .help("分析过的照片会记住结果，下次只分析新的或改过的照片")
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
                                                         set: { if !$0 { model.message = nil } })) {
            Button("好") { model.message = nil }
        }
    }

    private var confirmText: String {
        var s = "约 \(ByteCountFormatter.string(fromByteCount: model.selectedBytes, countStyle: .file))。"
        if model.selectedProtected > 0 { s += "其中 \(model.selectedProtected) 张是收藏、编辑过、在相册或已隐藏的照片。" }
        s += "macOS 还会再确认一次。删掉的照片在“最近删除”里保留 30 天。"
        return s
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.scanning { ProgressView(value: model.progress) }
            HStack(spacing: 18) {
                if model.grouping { ProgressView().controlSize(.small) }
                Text(model.status).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                Spacer()
                HStack(spacing: 6) {
                    Text("相似阈值").font(.callout)
                    Slider(value: $model.distance, in: 0.2...1.0, step: 0.05).frame(width: 110)
                    Text(String(format: "%.2f", model.distance)).font(.callout.monospacedDigit())
                }
                .help("越小越严格：只有很像的照片才会分到一组")
                HStack(spacing: 6) {
                    Text("时间窗口").font(.callout)
                    Slider(value: $model.windowMinutes, in: 1...60, step: 1).frame(width: 90)
                    Text("\(Int(model.windowMinutes)) 分钟").font(.callout.monospacedDigit())
                }
                .help("只比较这段时间内拍的照片")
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
