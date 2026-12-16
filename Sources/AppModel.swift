import AppKit
import Photos
import SwiftUI
import Vision

enum NavItem: Hashable {
    case similar
    case junk(Tag)
    case selected
    case deleted
}

final class AppModel: ObservableObject {
    // scan settings
    @Published var limitChoice = 500          // 0 = all
    @Published var allowICloud = true         // small previews only, never the original
    @Published var useOCR = true
    // grouping settings (changing them regroups in the background, no re-scan)
    @Published var distance: Double = 0.5 { didSet { regroup() } }
    @Published var windowMinutes: Double = 10 { didSet { regroup() } }

    // state
    @Published var authorized: Bool?
    @Published var scanning = false
    @Published var grouping = false
    @Published var progress = 0.0
    @Published var status = "点“开始分析”。分析只在这台 Mac 上进行，照片不会上传。"
    @Published var analysis = Analysis()
    @Published var features: [String: PhotoFeatures] = [:]
    @Published var selected = Set<String>()
    @Published var section: NavItem? = .similar
    @Published var message: String?
    @Published var busy = false
    // review
    @Published var focused: String?           // photo clicked last; Space previews it
    @Published var previewID: String?         // photo shown in the preview window
    @Published var confirmDelete = false
    @Published var confirmClearLog = false
    private var keyMonitor: Any?

    let cache = AnalysisCache()
    let log = DeletionLog()

    private var prints: [String: VNFeaturePrintObservation] = [:]
    private var assets: [String: PHAsset] = [:]
    private var order: [String] = []
    private var skipped = 0
    private let stopFlag = AtomicFlag()
    private let groupQueue = DispatchQueue(label: "photocleaner.group", qos: .userInitiated)
    private let latestGroup = AtomicCounter()

    var selectedBytes: Int64 { selected.reduce(0) { $0 + (features[$1]?.fileSize ?? 0) } }
    var selectedProtected: Int { selected.filter { features[$0]?.protected == true }.count }

    func asset(_ id: String) -> PHAsset? { assets[id] }
    func verdict(_ id: String) -> Verdict? { analysis.verdicts[id] }

    // MARK: scan

    func start() {
        guard !scanning else { return }
        Task { @MainActor in
            let ok = await PhotoLibrary.authorize()
            self.authorized = ok
            guard ok else { self.status = LibraryError.notAuthorized.errorDescription!; return }
            self.scan()
        }
    }

    /// Stops a running scan. What was analysed so far is shown and stays in the cache.
    func stop() { stopFlag.set(true) }

    private func scan() {
        scanning = true; progress = 0; selected = []; analysis = Analysis(); features = [:]
        focused = nil; previewID = nil
        status = "正在读取图库……"
        stopFlag.set(false)
        let limit = limitChoice == 0 ? nil : limitChoice
        let icloud = allowICloud
        let ocr = useOCR
        let cache = self.cache
        let stopFlag = self.stopFlag
        DispatchQueue.global(qos: .userInitiated).async {
            let list = PhotoLibrary.fetchAssets(limit: limit)
            let albums = PhotoLibrary.idsInUserAlbums()
            let cached = cache.loadAll()
            let box = ScanBox()
            let total = list.count
            let batch = 64
            var start = 0
            let began = Date()
            while start < total && !stopFlag.get() {
                let chunk = Array(list[start..<min(start + batch, total)])
                DispatchQueue.concurrentPerform(iterations: chunk.count) { i in
                    autoreleasepool {
                        let a = chunk[i]
                        var base = PhotoLibrary.baseFeatures(a, albumIDs: albums)
                        let mod = a.modificationDate?.timeIntervalSince1970 ?? 0
                        if let e = cached[a.localIdentifier], e.mod == mod,
                           let hit = AnalysisCache.decode(e),
                           hit.0.analysed, hit.1 != nil, hit.0.ocrDone || !ocr {
                            hit.0.apply(to: &base)
                            box.add(base, hit.1, fromCache: true)
                        } else if let cg = PhotoLibrary.image(for: a, side: 512, allowICloud: icloud) {
                            let r = Vision2.analyse(base, image: cg, wantText: ocr)
                            box.add(r.f, r.print, fromCache: false)
                            box.row(AnalysisCache.Row(id: a.localIdentifier, mod: mod,
                                                      part: VisionPart(r.f, ocrDone: ocr), print: r.print))
                        } else {
                            box.add(base, nil, fromCache: false)   // no preview: not cached, tried again next time
                        }
                    }
                }
                cache.save(box.takeRows())
                start += batch
                let done = box.count, hits = box.hits
                let fresh = done - hits
                let secs = Date().timeIntervalSince(began)
                DispatchQueue.main.async {
                    self.progress = Double(done) / Double(max(total, 1))
                    var s = "正在分析 \(done) / \(total) 张"
                    if hits > 0 { s += "（\(hits) 张用上次的结果）" }
                    if fresh > 50 && done < total {
                        let left = Double(total - done) * secs / Double(max(done, 1))
                        s += "，约剩 \(AppModel.duration(left))"
                    }
                    self.status = s + "……"
                }
            }
            let snapshot = box.snapshot()
            let stopped = stopFlag.get()
            DispatchQueue.main.async {
                self.assets = Dictionary(list.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
                self.order = list.map { $0.localIdentifier }.filter { snapshot.feats[$0] != nil }
                self.features = snapshot.feats
                self.prints = snapshot.prints
                self.skipped = snapshot.feats.values.filter { !$0.analysed }.count
                self.scanning = false
                self.regroup(preselect: true, note: stopped ? "已停止。" : "")
            }
        }
    }

    static func duration(_ s: Double) -> String {
        if s < 90 { return "1 分钟" }
        if s < 3600 { return "\(Int(s / 60)) 分钟" }
        return String(format: "%.1f 小时", s / 3600)
    }

    // MARK: grouping (background, debounced)

    func regroup(preselect: Bool = false, note: String = "") {
        guard !features.isEmpty else { return }
        var rules = Rules()
        rules.distance = Float(distance)
        rules.windowSeconds = windowMinutes * 60
        let prints = self.prints
        let list = order.compactMap { features[$0] }
        let token = latestGroup.next()
        let latest = latestGroup
        grouping = true
        groupQueue.asyncAfter(deadline: .now() + (preselect ? 0 : 0.3)) { [weak self] in
            guard latest.get() == token else { return }      // a newer slider value is waiting
            let result = Analyzer.run(list, rules: rules) { a, b in
                guard let pa = prints[a], let pb = prints[b] else { return nil }
                var d: Float = 0
                do { try pa.computeDistance(&d, to: pb) } catch { return nil }
                return d
            }
            DispatchQueue.main.async {
                guard let self, latest.get() == token else { return }
                self.apply(result, preselect: preselect, note: note)
            }
        }
    }

    private func apply(_ result: Analysis, preselect: Bool, note: String) {
        analysis = result
        grouping = false
        if preselect {
            selected = Set(result.verdicts.filter { $0.value.preselected }.map { $0.key })
        } else {
            selected = selected.filter { features[$0] != nil }   // keep your own ticks
        }
        let n = result.verdicts.values.filter { $0.suggestion == .delete }.count
        let junk = result.junk.values.reduce(0) { $0 + $1.count }
        var s = note + "分析了 \(features.count - skipped) 张：\(result.groups.count) 组相似照片，\(junk) 张命中单张规则，建议删除 \(n) 张。"
        if skipped > 0 {
            s += " \(skipped) 张没取到预览，只按截图标记判断"
            s += allowICloud ? "。" : "（可以打开“iCloud 小图”再分析）。"
        }
        status = s
    }

    // MARK: selection

    func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    func setGroup(_ g: SimilarGroup, keepBestOnly: Bool) {
        for id in g.members { selected.remove(id) }
        if keepBestOnly { for id in g.members.dropFirst() { selected.insert(id) } }
    }

    // MARK: delete / hide

    func deleteSelected() {
        let ids = Array(selected)
        guard !ids.isEmpty else { return }
        busy = true
        status = "正在准备删除记录……"
        // what the record keeps: date, size, tags and a small thumbnail made before the photo goes
        let items = ids.map { id in
            DeletedItem(id: id, takenAt: features[id]?.date, bytes: features[id]?.fileSize ?? 0,
                        tags: (analysis.verdicts[id]?.tags ?? []).map { $0.rawValue }, thumb: nil)
        }
        let thumbIDs = Array(ids.prefix(DeletionLog.maxThumbs))
        let thumbAssets = thumbIDs.compactMap { assets[$0] }
        Task { @MainActor in
            let thumbs = await Task.detached(priority: .userInitiated) { () -> [String: Data] in
                let out = LockedDict()
                DispatchQueue.concurrentPerform(iterations: thumbAssets.count) { i in
                    autoreleasepool {
                        let a = thumbAssets[i]
                        if let cg = PhotoLibrary.image(for: a, side: 240, allowICloud: false),
                           let jpg = ThumbJPEG.make(cg) { out.set(a.localIdentifier, jpg) }
                    }
                }
                return out.all()
            }.value
            do {
                let gone = try await PhotoLibrary.deletePhotos(ids: ids)
                let done = items.filter { gone.contains($0.id) }
                self.log.record(done, thumbs: thumbs)
                self.objectWillChange.send()
                self.cache.remove(Array(gone))
                self.remove(Array(gone))
                let bytes: Int64 = done.reduce(0) { $0 + $1.bytes }
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                self.message = "已删除 \(done.count) 张，约 \(size)。它们在“照片”的“最近删除”里，30 天内可以恢复。左边“已删除”里有记录。"
            } catch {
                let ns = error as NSError
                if ns.domain == PHPhotosErrorDomain && ns.code == 3072 {  // PHPhotosErrorUserCancelled
                    self.message = "你在系统确认框里取消了，没有删除任何照片。"
                } else {
                    self.message = "删除失败：\(error.localizedDescription)"
                }
                self.regroup()
            }
            self.busy = false
        }
    }

    func clearLog() {
        log.clear()
        objectWillChange.send()
    }

    func hide(_ ids: [String]) {
        busy = true
        Task { @MainActor in
            do {
                try await PhotoLibrary.hidePhotos(ids: ids)
                for id in ids { self.features[id]?.isHidden = true }
                self.regroup()
                self.message = "已把 \(ids.count) 张移到“已隐藏”。"
            } catch {
                self.message = "没有隐藏：\(error.localizedDescription)"
            }
            self.busy = false
        }
    }

    private func remove(_ ids: [String]) {
        let gone = Set(ids)
        if let f = focused, gone.contains(f) { focused = nil }
        if let p = previewID, gone.contains(p) { previewID = nil }
        for id in ids {
            features[id] = nil; prints[id] = nil; assets[id] = nil
        }
        selected.subtract(gone)
        order.removeAll { gone.contains($0) }
        regroup()
    }

    // MARK: lists for the views

    static let junkOrder: [Tag] = [.screenshot, .receipt, .tempInfo, .textPhoto, .tooDark, .tooBright, .veryBlurry, .utility, .idNumber]

    /// Every single-photo category, also the empty ones, so you can see what is checked.
    var junkSections: [(Tag, [String])] {
        AppModel.junkOrder.map { ($0, analysis.junk[$0] ?? []) }
    }

    /// Photos in the order they are shown on the right, for ← / → and the preview.
    var visibleIDs: [String] {
        switch section ?? .similar {
        case .similar: return analysis.groups.flatMap { $0.members }
        case .junk(let t): return analysis.junk[t] ?? []
        case .selected: return selectedSorted
        case .deleted: return []
        }
    }

    var selectedSorted: [String] {
        selected.sorted { (features[$0]?.date ?? .distantPast) > (features[$1]?.date ?? .distantPast) }
    }

    // MARK: keyboard: Space = preview, ← / → = previous / next photo, Esc = close preview

    func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self else { return e }
            return self.handleKey(e)     // nil = the app used the key
        }
    }

    private func handleKey(_ e: NSEvent) -> NSEvent? {
        if !e.modifierFlags.intersection([.command, .control, .option]).isEmpty { return e }
        if NSApp.keyWindow?.firstResponder is NSText { return e }     // typing somewhere
        if confirmDelete || confirmClearLog || message != nil { return e }                // an alert is open
        switch e.keyCode {
        case 49:  // Space
            if previewID != nil { previewID = nil; return nil }
            if let f = focused, features[f] != nil { previewID = f; return nil }
            return e
        case 53:  // Esc
            if previewID != nil { previewID = nil; return nil }
            return e
        case 123: return step(-1) ? nil : e   // ←
        case 124: return step(1) ? nil : e    // →
        default: return e
        }
    }

    /// Moves the focus (and the preview, if open) to the previous or next photo.
    @discardableResult
    func step(_ d: Int) -> Bool {
        let ids = visibleIDs
        guard !ids.isEmpty, let cur = previewID ?? focused, let i = ids.firstIndex(of: cur) else { return false }
        let next = ids[max(0, min(ids.count - 1, i + d))]
        focused = next
        if previewID != nil { previewID = next }
        return true
    }
}

/// Collects scan results from many threads.
final class ScanBox {
    private let lock = NSLock()
    private var feats = [String: PhotoFeatures]()
    private var prints = [String: VNFeaturePrintObservation]()
    private var rows = [AnalysisCache.Row]()
    private var cacheHits = 0

    func add(_ f: PhotoFeatures, _ p: VNFeaturePrintObservation?, fromCache: Bool) {
        lock.lock(); defer { lock.unlock() }
        feats[f.id] = f
        if let p { prints[f.id] = p }
        if fromCache { cacheHits += 1 }
    }

    func row(_ r: AnalysisCache.Row) { lock.lock(); rows.append(r); lock.unlock() }

    func takeRows() -> [AnalysisCache.Row] {
        lock.lock(); defer { lock.unlock() }
        let r = rows; rows = []
        return r
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return feats.count }
    var hits: Int { lock.lock(); defer { lock.unlock() }; return cacheHits }

    func snapshot() -> (feats: [String: PhotoFeatures], prints: [String: VNFeaturePrintObservation]) {
        lock.lock(); defer { lock.unlock() }
        return (feats, prints)
    }
}

final class AtomicFlag {
    private let lock = NSLock()
    private var v = false
    func set(_ x: Bool) { lock.lock(); v = x; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return v }
}

final class AtomicCounter {
    private let lock = NSLock()
    private var v = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; v += 1; return v }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return v }
}

final class LockedDict {
    private let lock = NSLock()
    private var d = [String: Data]()
    func set(_ k: String, _ v: Data) { lock.lock(); d[k] = v; lock.unlock() }
    func all() -> [String: Data] { lock.lock(); defer { lock.unlock() }; return d }
}
