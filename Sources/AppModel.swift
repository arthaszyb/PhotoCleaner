import AppKit
import Photos
import SwiftUI
import Vision

enum NavItem: Hashable {
    case similar        // groups where the app is sure which photo to keep
    case uncertain      // groups where you pick the keeper
    case junk(Tag)
    case selected
    case deleted
    case batches        // the whole-library batch run
}

final class AppModel: ObservableObject {
    // settings, remembered between launches
    @Published var limitChoice = Saved.int("limitChoice", 500) {        // photos per batch; 0 = the whole library at once
        didSet { Saved.set(limitChoice, "limitChoice") }
    }
    @Published var allowICloud = Saved.bool("allowICloud", true) {      // small previews only, never the original
        didSet { Saved.set(allowICloud, "allowICloud") }
    }
    @Published var useOCR = Saved.bool("useOCR", true) {
        didSet { Saved.set(useOCR, "useOCR") }
    }
    // grouping settings (changing them regroups in the background, no re-scan)
    @Published var distance = Saved.double("distance", 0.5) {
        didSet { Saved.set(distance, "distance"); regroup() }
    }
    @Published var windowMinutes = Saved.double("windowMinutes", 3) {
        didSet { Saved.set(windowMinutes, "windowMinutes"); regroup() }
    }

    // state
    @Published var authorized: Bool?
    @Published var limitedAccess = false      // you allowed only some photos
    @Published var messageOffersPhotos = false // the open message gets an "Open Photos" button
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
    // batches
    @Published var batchLabel = ""           // which part of the library is on screen
    @Published var runningAll = false
    @Published var batchRecords: [BatchRecord] = []
    @Published var runSize = 0
    @Published var runMade: Date?
    @Published var currentBatch: Int?         // number of the whole-library batch on screen, nil = a normal batch
    // review
    @Published var focused: String?           // photo clicked last; Space previews it
    @Published var previewID: String?         // photo shown in the preview window
    @Published var confirmDelete = false
    @Published var confirmClearLog = false
    private var keyMonitor: Any?

    let cache = AnalysisCache()
    let log = DeletionLog()
    let batchStore = BatchStore()

    private var prints: [String: VNFeaturePrintObservation] = [:]
    private var assets: [String: PHAsset] = [:]
    private var order: [String] = []
    private var skipped = 0
    private var userKept = Set<String>()       // photos you chose with "keep this one"
    private var library: [PHAsset] = []        // the whole library, newest first
    private var libraryIndex: [String: Int] = [:]
    private var albumIDs = Set<String>()
    /// First photo of the next normal batch. Remembered, so "Next batch" still works after you quit the app.
    private var nextStartID: String? = UserDefaults.standard.string(forKey: "nextStartID") {
        didSet { UserDefaults.standard.set(nextStartID, forKey: "nextStartID") }
    }
    private var activity: NSObjectProtocol?
    private let stopFlag = AtomicFlag()
    private let groupQueue = DispatchQueue(label: "photocleaner.group", qos: .userInitiated)
    private let latestGroup = AtomicCounter()

    init() {
        if let saved = batchStore.load() {
            batchRecords = saved.batches.map { r in
                var r = r
                if r.state == .working { r.state = .stopped }
                return r
            }
            runSize = saved.size
            runMade = saved.made
        }
    }

    var selectedBytes: Int64 { selected.reduce(0) { $0 + (features[$1]?.fileSize ?? 0) } }
    var selectedProtected: Int { selected.filter { features[$0]?.protected == true }.count }
    var selectedInAlbum: Int { selected.filter { features[$0]?.inUserAlbum == true }.count }
    var confidentGroups: [SimilarGroup] { analysis.groups.filter { $0.confident } }
    var uncertainGroups: [SimilarGroup] { analysis.groups.filter { !$0.confident } }

    func asset(_ id: String) -> PHAsset? { assets[id] }
    func verdict(_ id: String) -> Verdict? { analysis.verdicts[id] }

    // MARK: batches

    /// The next batch: as many photos as you chose, extended to the next pause in shooting so a burst is never cut in two.
    static func range(in lib: [PHAsset], from start: Int, size: Int, gap: Double) -> Range<Int> {
        let n = lib.count
        guard start < n else { return n..<n }
        if size <= 0 { return start..<n }
        var end = min(start + size, n)
        let cap = min(n, start + size + size / 2)
        while end < cap, let a = lib[end - 1].creationDate, let b = lib[end].creationDate,
              a.timeIntervalSince(b) <= gap {
            end += 1
        }
        return start..<end
    }

    var canGoNext: Bool {
        guard !scanning else { return false }
        if let c = currentBatch { return batchRecords.contains { $0.number > c } }
        return nextStartID != nil
    }

    var remainingAfterBatch: Int {
        guard let id = nextStartID, let i = libraryIndex[id] else { return 0 }
        return library.count - i
    }

    private func setLibrary(_ list: [PHAsset], albums: Set<String>) {
        library = list
        albumIDs = albums
        var idx = [String: Int](minimumCapacity: list.count)
        for (i, a) in list.enumerated() { idx[a.localIdentifier] = i }
        libraryIndex = idx
    }

    /// Authorises, reads the list of photos (not the photos themselves) and then runs `then` on the main thread.
    private func withLibrary(reload: Bool, then: @escaping () -> Void) {
        Task { @MainActor in
            let access = await PhotoLibrary.authorize()
            self.authorized = access != .denied
            self.limitedAccess = access == .limited
            guard access != .denied else { self.status = LibraryError.notAuthorized.errorDescription!; return }
            if !reload && !self.library.isEmpty { then(); return }
            self.status = "正在读取图库……"
            DispatchQueue.global(qos: .userInitiated).async {
                let list = PhotoLibrary.fetchAssets(limit: nil)
                let albums = PhotoLibrary.idsInUserAlbums()
                DispatchQueue.main.async {
                    self.setLibrary(list, albums: albums)
                    then()
                }
            }
        }
    }

    private func label(_ r: Range<Int>, number: Int?) -> String {
        guard !r.isEmpty else { return "" }
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .none
        let newest = library[r.lowerBound].creationDate.map { f.string(from: $0) } ?? "?"
        let oldest = library[r.upperBound - 1].creationDate.map { f.string(from: $0) } ?? "?"
        var s = number.map { "第 \($0) 批：" } ?? ""
        s += "第 \(r.lowerBound + 1)–\(r.upperBound) 张（共 \(library.count) 张），\(oldest) 至 \(newest)"
        return s
    }

    // MARK: scan

    /// Analyses the newest batch.
    func start() {
        guard !scanning else { return }
        withLibrary(reload: true) {
            self.currentBatch = nil
            self.scan(AppModel.range(in: self.library, from: 0, size: self.limitChoice, gap: self.windowMinutes * 60), number: nil)
        }
    }

    /// The next batch of the same size, after the photos on screen.
    func nextBatch() {
        guard !scanning else { return }
        if let c = currentBatch {
            if let next = batchRecords.first(where: { $0.number > c }) { openBatch(next.number) }
            return
        }
        guard let id = nextStartID else { return }
        withLibrary(reload: false) {     // after a relaunch the photo list is read first
            guard let i = self.libraryIndex[id] else {
                self.nextStartID = nil
                self.status = "上次停下的那张照片已经不在图库里了。请点“开始分析”，从最新的照片重新开始。"
                return
            }
            self.scan(AppModel.range(in: self.library, from: i, size: self.limitChoice, gap: self.windowMinutes * 60), number: nil)
        }
    }

    /// Stops a running scan. What was analysed so far is shown and stays in the cache.
    func stop() { stopFlag.set(true) }

    private func beginBusyWork() {
        // long runs: keep the Mac from going to sleep while the screen is off
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                             reason: "Analysing the photo library")
        }
    }

    private func endBusyWork() {
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
    }

    private func scan(_ r: Range<Int>, number: Int?) {
        guard !r.isEmpty else { status = "没有更多照片了。"; return }
        let list = Array(library[r])
        nextStartID = r.upperBound < library.count ? library[r.upperBound].localIdentifier : nil
        batchLabel = label(r, number: number)
        scanning = true; progress = 0; selected = []; analysis = Analysis(); features = [:]
        focused = nil; previewID = nil
        section = .similar
        status = "正在分析……"
        stopFlag.set(false)
        beginBusyWork()
        let albums = albumIDs, icloud = allowICloud, ocr = useOCR, cache = self.cache, stopFlag = self.stopFlag
        let total = list.count
        let began = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            let res = AppModel.analyse(list, albums: albums, cache: cache, icloud: icloud, ocr: ocr, stop: stopFlag) { done, hits in
                let secs = Date().timeIntervalSince(began)
                DispatchQueue.main.async {
                    self.progress = Double(done) / Double(max(total, 1))
                    var s = "正在分析 \(done) / \(total) 张"
                    if hits > 0 { s += "（\(hits) 张用上次的结果）" }
                    if done - hits > 50 && done < total {
                        s += "，约剩 \(AppModel.duration(Double(total - done) * secs / Double(max(done, 1))))"
                    }
                    self.status = s + "……"
                }
            }
            let stopped = stopFlag.get()
            DispatchQueue.main.async {
                self.assets = Dictionary(list.map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
                self.order = list.map { $0.localIdentifier }.filter { res.feats[$0] != nil }
                self.features = res.feats
                self.prints = res.prints
                self.skipped = res.feats.values.filter { !$0.analysed }.count
                self.scanning = false
                self.endBusyWork()
                self.regroup(preselect: true, note: stopped ? "已停止。" : "")
            }
        }
    }

    /// Analyses a list of photos: cached results where the photo has not changed, Vision for the rest.
    /// Runs on a background thread. progress(done, cacheHits) is called after every chunk.
    static func analyse(_ list: [PHAsset], albums: Set<String>, cache: AnalysisCache, icloud: Bool, ocr: Bool,
                        stop: AtomicFlag, progress: (Int, Int) -> Void)
        -> (feats: [String: PhotoFeatures], prints: [String: VNFeaturePrintObservation]) {
        let meta = cache.loadMeta(ids: list.map { $0.localIdentifier })
        let box = ScanBox()
        let chunkSize = 64
        var start = 0
        while start < list.count && !stop.get() {
            let chunk = Array(list[start..<min(start + chunkSize, list.count)])
            DispatchQueue.concurrentPerform(iterations: chunk.count) { i in
                autoreleasepool {
                    let a = chunk[i]
                    var base = PhotoLibrary.baseFeatures(a, albumIDs: albums)
                    let mod = a.modificationDate?.timeIntervalSince1970 ?? 0
                    if let e = meta[a.localIdentifier], e.mod == mod, e.hasPrint,
                       let part = AnalysisCache.decodePart(e.part), part.analysed, part.ocrDone || !ocr {
                        part.apply(to: &base)
                        box.add(base, nil, fromCache: true)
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
            start += chunkSize
            progress(box.count, box.hitCount)
        }
        // feature prints of the cached photos, read once for this batch only
        var snap = box.snapshot()
        for (id, d) in cache.loadPrints(ids: box.hitIDs()) where snap.prints[id] == nil {
            if let p = AnalysisCache.decodePrint(d) { snap.prints[id] = p }
        }
        return snap
    }

    // MARK: whole library in batches

    /// Analyses the whole library batch by batch in the background. Each batch gets a summary you can open later.
    /// Stopping keeps everything analysed so far; running it again reuses those results and is quick.
    func runWholeLibrary() {
        guard !scanning else { return }
        withLibrary(reload: true) { self.startWholeRun() }
    }

    private func startWholeRun() {
        let size = limitChoice == 0 ? 2000 : limitChoice
        let gap = windowMinutes * 60
        // the same batches as last time keep their "reviewed" mark
        let old = Dictionary(batchRecords.map { ($0.firstID, $0) }, uniquingKeysWith: { a, _ in a })
        var ranges: [Range<Int>] = []
        var i = 0
        while i < library.count {
            let r = AppModel.range(in: library, from: i, size: size, gap: gap)
            ranges.append(r); i = r.upperBound
        }
        guard !ranges.isEmpty else { status = "图库里没有照片。"; return }
        batchRecords = ranges.enumerated().map { (k, r) -> BatchRecord in
            var rec = BatchRecord(number: k + 1, firstID: library[r.lowerBound].localIdentifier,
                                  lastID: library[r.upperBound - 1].localIdentifier,
                                  newest: library[r.lowerBound].creationDate,
                                  oldest: library[r.upperBound - 1].creationDate, count: r.count)
            if let o = old[rec.firstID], o.lastID == rec.lastID, o.state == .reviewed { rec.state = .reviewed }
            return rec
        }
        runSize = size
        runMade = Date()
        saveRun()
        currentBatch = nil
        section = .batches
        scanning = true; runningAll = true; progress = 0
        stopFlag.set(false)
        beginBusyWork()

        let lists = ranges.map { Array(library[$0]) }
        let albums = albumIDs, icloud = allowICloud, ocr = useOCR, cache = self.cache, stopFlag = self.stopFlag
        var rules = Rules()
        rules.distance = Float(distance)
        rules.windowSeconds = gap
        let total = library.count
        let began = Date()
        DispatchQueue.global(qos: .userInitiated).async {
            var doneBefore = 0
            for (k, list) in lists.enumerated() {
                if stopFlag.get() { break }
                DispatchQueue.main.async { self.setRecord(k) { if $0.state != .reviewed { $0.state = .working } } }
                let r = AppModel.analyse(list, albums: albums, cache: cache, icloud: icloud, ocr: ocr, stop: stopFlag) { done, _ in
                    let all = doneBefore + done
                    let secs = Date().timeIntervalSince(began)
                    DispatchQueue.main.async {
                        self.progress = Double(all) / Double(max(total, 1))
                        var s = "整库分析：第 \(k + 1) / \(lists.count) 批，已完成 \(all) / \(total) 张"
                        if all > 200 && all < total {
                            s += "，约剩 \(AppModel.duration(Double(total - all) * secs / Double(max(all, 1))))"
                        }
                        self.status = s + "……"
                    }
                }
                let stoppedHere = stopFlag.get() && r.feats.count < list.count
                let a = Analyzer.run(list.compactMap { r.feats[$0.localIdentifier] }, rules: rules) { x, y in
                    AppModel.distance(r.prints, x, y)
                }
                let suggested = a.verdicts.filter { $0.value.suggestion == .delete }.map { $0.key }
                let bytes = suggested.reduce(Int64(0)) { $0 + (r.feats[$1]?.fileSize ?? 0) }
                DispatchQueue.main.async {
                    self.setRecord(k) { rec in
                        rec.groups = a.groups.count
                        rec.needsPick = a.groups.filter { !$0.confident }.count
                        rec.suggested = suggested.count
                        rec.suggestedBytes = bytes
                        rec.junk = a.junk.values.reduce(0) { $0 + $1.count }
                        if rec.state != .reviewed { rec.state = stoppedHere ? .stopped : .ready }
                    }
                    self.saveRun()
                }
                doneBefore += list.count
            }
            let stopped = stopFlag.get()
            DispatchQueue.main.async {
                self.scanning = false
                self.runningAll = false
                self.endBusyWork()
                for k in self.batchRecords.indices where self.batchRecords[k].state == .waiting || self.batchRecords[k].state == .working {
                    self.batchRecords[k].state = .stopped
                }
                self.saveRun()
                let ready = self.batchRecords.filter { $0.state == .ready || $0.state == .reviewed }.count
                let n = self.batchRecords.reduce(0) { $0 + $1.suggested }
                let bytes = self.batchRecords.reduce(Int64(0)) { $0 + $1.suggestedBytes }
                self.status = (stopped ? "已停止。" : "整库分析完成。")
                    + "\(ready) / \(self.batchRecords.count) 批已分析，共建议删除 \(n) 张，约 \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))。在左边“整库分批”里逐批查看。"
            }
        }
    }

    private func setRecord(_ k: Int, _ change: (inout BatchRecord) -> Void) {
        guard batchRecords.indices.contains(k) else { return }
        change(&batchRecords[k])
    }

    private func saveRun() {
        batchStore.save(BatchStore.Saved(size: runSize, made: runMade ?? Date(), batches: batchRecords))
    }

    /// Opens one batch of the whole-library run. Its photos were analysed already, so this is quick.
    func openBatch(_ number: Int) {
        guard !scanning, let rec = batchRecords.first(where: { $0.number == number }) else { return }
        withLibrary(reload: false) {
            var r: Range<Int>?
            if let a = self.libraryIndex[rec.firstID], let b = self.libraryIndex[rec.lastID], a <= b {
                r = a..<(b + 1)
            } else if let newest = rec.newest, let oldest = rec.oldest {
                // first or last photo was deleted since: find the batch by its dates
                let idx = self.library.indices.filter { i in
                    guard let d = self.library[i].creationDate else { return false }
                    return d <= newest && d >= oldest
                }
                if let lo = idx.first, let hi = idx.last { r = lo..<(hi + 1) }
            }
            guard let range = r else { self.status = "第 \(number) 批的照片已经不在图库里了。"; return }
            self.currentBatch = number
            self.scan(range, number: number)
        }
    }

    func markReviewed(_ number: Int, _ done: Bool = true) {
        guard let k = batchRecords.firstIndex(where: { $0.number == number }) else { return }
        batchRecords[k].state = done ? .reviewed : .ready
        saveRun()
    }

    /// "Done with this batch": marks it reviewed and opens the next batch you have not reviewed.
    func finishBatch() {
        guard let c = currentBatch else { return }
        markReviewed(c)
        if let next = batchRecords.first(where: { $0.number > c && $0.state != .reviewed }) {
            openBatch(next.number)
        } else {
            section = .batches
            status = "后面没有没看过的批次了。"
        }
    }

    func clearRun() {
        batchRecords = []; runMade = nil; runSize = 0; currentBatch = nil
        batchStore.clear()
    }

    static func distance(_ prints: [String: VNFeaturePrintObservation], _ a: String, _ b: String) -> Float? {
        guard let pa = prints[a], let pb = prints[b] else { return nil }
        var d: Float = 0
        do { try pa.computeDistance(&d, to: pb) } catch { return nil }
        return d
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
        let kept = userKept
        let list = order.compactMap { id -> PhotoFeatures? in
            guard var f = features[id] else { return nil }
            f.userKept = kept.contains(id)
            return f
        }
        let token = latestGroup.next()
        let latest = latestGroup
        grouping = true
        groupQueue.asyncAfter(deadline: .now() + (preselect ? 0 : 0.3)) { [weak self] in
            guard latest.get() == token else { return }      // a newer slider value is waiting
            let result = Analyzer.run(list, rules: rules) { a, b in AppModel.distance(prints, a, b) }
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
        let sure = result.groups.filter { $0.confident }.count
        var s = note + "分析了 \(features.count - skipped) 张：\(sure) 组有把握，\(result.groups.count - sure) 组需要你挑，\(junk) 张命中单张规则，预先勾选 \(n) 张。"
        if result.skippedGroups > 0 { s += " 另有 \(result.skippedGroups) 组相似照片都是收藏、编辑过或隐藏的，没有列出。" }
        if limitedAccess { s += " 你只允许了部分照片，没选的照片不会被分析。" }
        // keep the whole-library list in step with what you see after ticking changes or deletions
        if let c = currentBatch, let k = batchRecords.firstIndex(where: { $0.number == c }) {
            let ids = result.verdicts.filter { $0.value.suggestion == .delete }.map { $0.key }
            batchRecords[k].groups = result.groups.count
            batchRecords[k].needsPick = result.groups.count - sure
            batchRecords[k].suggested = ids.count
            batchRecords[k].suggestedBytes = ids.reduce(Int64(0)) { $0 + (features[$1]?.fileSize ?? 0) }
            batchRecords[k].junk = junk
            saveRun()
        }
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
        if keepBestOnly { for id in g.members.dropFirst() where features[id]?.protected != true { selected.insert(id) } }
    }

    /// "Keep this one": it becomes the kept photo of its group, the others are ticked
    /// (favourites, edited and hidden photos stay unticked), and the group counts as decided.
    func setKeeper(_ id: String, in g: SimilarGroup) {
        userKept.subtract(g.members)
        userKept.insert(id)
        for m in g.members {
            if m == id { selected.remove(m) } else if features[m]?.protected != true { selected.insert(m) }
        }
        regroup()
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
                self.message = "已删除 \(done.count) 张，约 \(size)。它们在“照片”的“最近删除”里，30 天内可以恢复，30 天后系统才真正释放空间。左边“已删除”里有记录。"
                self.messageOffersPhotos = true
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
        userKept.subtract(gone)
        order.removeAll { gone.contains($0) }
        if !library.isEmpty {
            setLibrary(library.filter { !gone.contains($0.localIdentifier) }, albums: albumIDs)
        }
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
        case .similar: return confidentGroups.flatMap { $0.members }
        case .uncertain: return uncertainGroups.flatMap { $0.members }
        case .junk(let t): return analysis.junk[t] ?? []
        case .selected: return selectedSorted
        case .deleted, .batches: return []
        }
    }

    /// Where the ticked photos come from, for the delete confirmation: "相似照片 120 张，截图 40 张".
    var selectedBreakdown: String {
        let inGroups = Set(analysis.groups.flatMap { $0.members })
        var junkOf: [String: Tag] = [:]
        for (t, ids) in analysis.junk { for id in ids { junkOf[id] = t } }
        var similar = 0, other = 0
        var byTag: [Tag: Int] = [:]
        for id in selected {
            if inGroups.contains(id) { similar += 1 } else if let t = junkOf[id] { byTag[t, default: 0] += 1 } else { other += 1 }
        }
        var parts: [String] = []
        if similar > 0 { parts.append("相似照片 \(similar) 张") }
        for t in AppModel.junkOrder { if let n = byTag[t] { parts.append("\(t.rawValue) \(n) 张") } }
        if other > 0 { parts.append("其他 \(other) 张") }
        return parts.joined(separator: "，")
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
        case 7:   // X: tick or untick the selected photo
            guard let f = focused, features[f] != nil else { return e }
            toggle(f); return nil
        case 40:  // K: keep the selected photo, tick the rest of its group
            guard let f = focused, let g = analysis.groups.first(where: { $0.members.contains(f) }) else { return e }
            setKeeper(f, in: g); return nil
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
    private var hits = [String]()

    func add(_ f: PhotoFeatures, _ p: VNFeaturePrintObservation?, fromCache: Bool) {
        lock.lock(); defer { lock.unlock() }
        feats[f.id] = f
        if let p { prints[f.id] = p }
        if fromCache { cacheHits += 1; hits.append(f.id) }
    }

    func hitIDs() -> [String] { lock.lock(); defer { lock.unlock() }; return hits }

    func row(_ r: AnalysisCache.Row) { lock.lock(); rows.append(r); lock.unlock() }

    func takeRows() -> [AnalysisCache.Row] {
        lock.lock(); defer { lock.unlock() }
        let r = rows; rows = []
        return r
    }

    var count: Int { lock.lock(); defer { lock.unlock() }; return feats.count }
    var hitCount: Int { lock.lock(); defer { lock.unlock() }; return cacheHits }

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

/// Settings kept in UserDefaults between launches.
enum Saved {
    static func int(_ key: String, _ fallback: Int) -> Int {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.integer(forKey: key)
    }
    static func bool(_ key: String, _ fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.bool(forKey: key)
    }
    static func double(_ key: String, _ fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.double(forKey: key)
    }
    static func set(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: key) }
}
