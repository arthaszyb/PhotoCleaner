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
    case videos         // all videos, largest first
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
    // videos
    @Published var videos: [PhotoLibrary.VideoItem] = []
    @Published var loadingVideos = false
    // review helpers
    @Published var reviewedGroups = Set<String>()   // groups you marked as looked at (this session)
    @Published var junkAgeDays = 0                  // single-photo lists: 0 = all, else only photos older than this
    @Published var scanning = false
    @Published var grouping = false
    @Published var progress = 0.0
    @Published var status = L("Press “Start”. Analysis runs only on this Mac; no photo is uploaded.")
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
    let personalStore = PersonalStore()
    /// What the app has learned from your "Keep this one" choices. Stays on this Mac.
    @Published var personal = Personal()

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
    private var videoAssets: [String: PHAsset] = [:]
    private var videoBytes: [String: Int64] = [:]
    private var watcher: LibraryWatcher?
    private let stopFlag = AtomicFlag()
    private let groupQueue = DispatchQueue(label: "photocleaner.group", qos: .userInitiated)
    private let latestGroup = AtomicCounter()

    init() {
        personal = personalStore.load()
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

    var selectedBytes: Int64 { selected.reduce(0) { $0 + bytes($1) } }
    /// Size of a photo or a video: everything deleting it frees.
    func bytes(_ id: String) -> Int64 { features[id]?.fileSize ?? videoBytes[id] ?? 0 }
    var selectedProtected: Int { selected.filter { features[$0]?.protected == true }.count }
    var selectedInAlbum: Int { selected.filter { features[$0]?.inUserAlbum == true }.count }
    var confidentGroups: [SimilarGroup] { analysis.groups.filter { $0.confident } }
    var uncertainGroups: [SimilarGroup] { analysis.groups.filter { !$0.confident } }

    func asset(_ id: String) -> PHAsset? { assets[id] ?? videoAssets[id] }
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
            self.watchLibrary()
            if !reload && !self.library.isEmpty { then(); return }
            self.status = L("Reading the photo library…")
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
        var s = number.map { LF("Batch %ld: ", $0) } ?? ""
        s += LF("photos %ld–%ld of %ld, %@ to %@", r.lowerBound + 1, r.upperBound, library.count, oldest, newest)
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
                self.status = L("The photo where you stopped last time is no longer in the library. Press “Start” to begin again from the newest photos.")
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
        guard !r.isEmpty else { status = L("No more photos."); return }
        let list = Array(library[r])
        nextStartID = r.upperBound < library.count ? library[r.upperBound].localIdentifier : nil
        batchLabel = label(r, number: number)
        scanning = true; progress = 0; analysis = Analysis(); features = [:]
        selected = selected.filter { videoBytes[$0] != nil }   // video ticks stay; photo ticks belong to the old batch
        focused = nil; previewID = nil
        section = .similar
        status = L("Analysing…")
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
                    var s = LF("Analysing %ld of %ld photos", done, total)
                    if hits > 0 { s += LF(" (%ld from last time)", hits) }
                    if done - hits > 50 && done < total {
                        s += LF(", about %@ left", AppModel.duration(Double(total - done) * secs / Double(max(done, 1))))
                    }
                    self.status = s + "…"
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
                self.regroup(preselect: true, note: stopped ? L("Stopped. ") : "")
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
        guard !ranges.isEmpty else { status = L("The library has no photos."); return }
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
        var r0 = Rules()
        r0.distance = Float(distance)
        r0.windowSeconds = gap
        r0.personal = personal.weights
        let rules = r0                       // immutable copy for the background thread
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
                        var s = LF("Whole library: batch %ld of %ld, %ld of %ld photos done", k + 1, lists.count, all, total)
                        if all > 200 && all < total {
                            s += LF(", about %@ left", AppModel.duration(Double(total - all) * secs / Double(max(all, 1))))
                        }
                        self.status = s + "…"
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
                self.status = (stopped ? L("Stopped. ") : L("Whole library analysed. "))
                    + LF("%ld of %ld batches analysed; %ld photos suggested for deletion, about %@. Review them batch by batch under “Whole library” on the left.", ready, self.batchRecords.count, n, ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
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
            guard let range = r else { self.status = LF("The photos of batch %ld are no longer in the library.", number); return }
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
            status = L("No unreviewed batches left after this one.")
        }
    }

    /// Forgets what was learned from your choices.
    func resetPersonal() {
        personal = Personal()
        personalStore.save(personal)
        regroup()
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
        if s < 90 { return L("1 minute") }
        if s < 3600 { return LF("%ld minutes", Int(s / 60)) }
        return LF("%.1f hours", s / 3600)
    }

    // MARK: grouping (background, debounced)

    func regroup(preselect: Bool = false, note: String = "") {
        guard !features.isEmpty else {
            analysis = Analysis()            // everything on screen was deleted: no stale groups
            return
        }
        var r0 = Rules()
        r0.distance = Float(distance)
        r0.windowSeconds = windowMinutes * 60
        r0.personal = personal.weights
        let rules = r0                       // immutable copy for the background queue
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
        let videoTicks = selected.filter { videoBytes[$0] != nil }   // videos are not part of the analysis
        if preselect {
            selected = Set(result.verdicts.filter { $0.value.preselected }.map { $0.key }).union(videoTicks)
        } else {
            selected = selected.filter { features[$0] != nil }.union(videoTicks)   // keep your own ticks
        }
        let n = result.verdicts.values.filter { $0.suggestion == .delete }.count
        let junk = result.junk.values.reduce(0) { $0 + $1.count }
        let sure = result.groups.filter { $0.confident }.count
        var s = note + LF("Analysed %ld photos: %ld confident groups, %ld groups need your pick, %ld photos caught by single-photo rules, %ld pre-ticked.", features.count - skipped, sure, result.groups.count - sure, junk, n)
        if result.skippedGroups > 0 { s += LF(" %ld more similar groups are not listed because they are all favourites, edited or hidden.", result.skippedGroups) }
        if limitedAccess { s += L(" You allowed only some photos; the others are not analysed.") }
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
            s += LF(" %ld photos had no preview and were judged by the screenshot flag only", skipped)
            s += allowICloud ? L(".") : L(" (turn on “iCloud previews” in Settings and analyse again).")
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
        // the app's own pick lost to yours: learn from it, so later groups lean your way
        if g.bestID != id, !userKept.contains(g.bestID) {
            let members = g.members.compactMap { features[$0] }
            let v = Analyzer.vectors(members)
            if let mine = v[id], let theirs = v[g.bestID] {
                personal.learn(chosen: mine, over: theirs)
                personalStore.save(personal)
            }
        }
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
        status = L("Preparing the deletion record…")
        // what the record keeps: date, size, tags and a small thumbnail made before the photo goes
        let videoDates = Dictionary(videos.map { ($0.id, $0.date) }, uniquingKeysWith: { a, _ in a })
        let items = ids.map { id -> DeletedItem in
            let isVideo = videoBytes[id] != nil
            let tags = isVideo ? [L("Video")] : (analysis.verdicts[id]?.tags ?? []).map { $0.label }
            return DeletedItem(id: id, takenAt: features[id]?.date ?? (videoDates[id] ?? nil), bytes: bytes(id),
                               tags: tags, thumb: nil)
        }
        let thumbIDs = Array(ids.prefix(DeletionLog.maxThumbs))
        let thumbAssets = thumbIDs.compactMap { asset($0) }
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
                var m = LF("Deleted %ld items, about %@. They are in Recently Deleted in Photos and can be restored for 30 days; the space is freed after that. The Deleted page on the left keeps a record.", done.count, size)
                let missing = ids.count - done.count
                if missing > 0 { m += LF(" %ld more were already gone from the library (perhaps deleted in Photos) and are not counted.", missing) }
                self.message = m
                self.messageOffersPhotos = true
            } catch {
                let ns = error as NSError
                if ns.domain == PHPhotosErrorDomain && ns.code == 3072 {  // PHPhotosErrorUserCancelled
                    self.message = L("You cancelled in the system dialog; nothing was deleted.")
                } else {
                    self.message = LF("Deleting failed: %@", error.localizedDescription)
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
                self.message = LF("Moved %ld photos to Hidden.", ids.count)
            } catch {
                self.message = LF("Not hidden: %@", error.localizedDescription)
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
            videoAssets[id] = nil; videoBytes[id] = nil
        }
        if videos.contains(where: { gone.contains($0.id) }) { videos.removeAll { gone.contains($0.id) } }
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
        case .junk(let t): return junkIDs(t)
        case .videos: return videos.map { $0.id }
        case .selected: return selectedSorted
        case .deleted, .batches: return []
        }
    }

    /// Where the ticked photos come from, for the delete confirmation: "120 similar photos, 40 screenshots".
    var selectedBreakdown: String {
        let inGroups = Set(analysis.groups.flatMap { $0.members })
        var junkOf: [String: Tag] = [:]
        for (t, ids) in analysis.junk { for id in ids { junkOf[id] = t } }
        var similar = 0, other = 0, vids = 0
        var byTag: [Tag: Int] = [:]
        for id in selected {
            if videoBytes[id] != nil { vids += 1 } else if inGroups.contains(id) { similar += 1 } else if let t = junkOf[id] { byTag[t, default: 0] += 1 } else { other += 1 }
        }
        var parts: [String] = []
        if similar > 0 { parts.append(LF("%ld similar photos", similar)) }
        for t in AppModel.junkOrder { if let n = byTag[t] { parts.append(LF("%@: %ld", t.label, n)) } }
        if vids > 0 { parts.append(LF("%ld videos", vids)) }
        if other > 0 { parts.append(LF("%ld other", other)) }
        return parts.joined(separator: L(", "))
    }

    /// A single-photo list, with the age filter applied.
    func junkIDs(_ t: Tag) -> [String] {
        let ids = analysis.junk[t] ?? []
        guard junkAgeDays > 0 else { return ids }
        let cutoff = Date().addingTimeInterval(-Double(junkAgeDays) * 86_400)
        return ids.filter { (features[$0]?.date ?? Date()) < cutoff }
    }

    // MARK: groups you have looked at

    static func key(_ g: SimilarGroup) -> String { g.members.sorted().joined(separator: "|") }
    func isReviewed(_ g: SimilarGroup) -> Bool { reviewedGroups.contains(AppModel.key(g)) }
    func toggleReviewed(_ g: SimilarGroup) {
        let k = AppModel.key(g)
        if reviewedGroups.contains(k) { reviewedGroups.remove(k) } else { reviewedGroups.insert(k) }
    }

    // MARK: why this photo

    /// Where a photo stands in its group on the things the ranking looks at, for the preview.
    func explanation(_ id: String) -> String? {
        guard let g = analysis.groups.first(where: { $0.members.contains(id) }), g.members.count > 1,
              let me = features[id] else { return nil }
        let members = g.members.compactMap { features[$0] }
        func place(_ v: (PhotoFeatures) -> Double?) -> String? {
            guard let mine = v(me) else { return nil }
            let better = members.filter { (v($0) ?? -Double.infinity) > mine }.count
            return LF("#%ld", better + 1)
        }
        var parts: [String] = []
        if let s = place({ $0.subjectSharpness ?? $0.sharpness }) { parts.append(LF("sharpness %@", s)) }
        if let s = place({ p in p.faceQuality.map { Double($0) } }) { parts.append(LF("faces %@", s)) }
        if let s = place({ p in p.aesthetics.map { Double($0) } }) { parts.append(LF("aesthetics score %@", s)) }
        if let s = place({ -(abs($0.brightness - 0.5) + $0.darkFraction + $0.brightFraction) }) { parts.append(LF("exposure %@", s)) }
        if me.facesWithEyes > 0 { parts.append(me.eyesClosed > 0 ? L("someone's eyes are closed") : L("no closed eyes")) }
        let sure = g.confident ? L("Both methods agree.") : L("The two methods disagree or the difference is small.")
        return LF("Among the %ld photos of this group: %@. %@", members.count, parts.joined(separator: L(", ")), sure)
    }

    // MARK: videos

    /// Reads the list of videos and their sizes (no video data).
    func loadVideos() {
        guard !loadingVideos else { return }
        loadingVideos = true
        withLibrary(reload: false) {
            DispatchQueue.global(qos: .userInitiated).async {
                let r = PhotoLibrary.fetchVideos()
                DispatchQueue.main.async {
                    self.videoAssets = r.assets
                    self.videoBytes = Dictionary(r.items.map { ($0.id, $0.bytes) }, uniquingKeysWith: { a, _ in a })
                    self.videos = r.items
                    self.loadingVideos = false
                }
            }
        }
    }

    // MARK: changes made in Photos

    /// Photos deleted in Apple's Photos app while this app is open disappear from the lists here too.
    private func watchLibrary() {
        guard watcher == nil else { return }
        let w = LibraryWatcher { [weak self] change in
            DispatchQueue.main.async {
                guard let self else { return }
                var gone: [String] = []
                for (id, a) in self.assets where change.changeDetails(for: a)?.objectWasDeleted == true { gone.append(id) }
                for (id, a) in self.videoAssets where change.changeDetails(for: a)?.objectWasDeleted == true { gone.append(id) }
                if !gone.isEmpty { self.remove(gone) }
            }
        }
        PHPhotoLibrary.shared().register(w)
        watcher = w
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
            if let f = focused, asset(f) != nil { previewID = f; return nil }
            return e
        case 53:  // Esc
            if previewID != nil { previewID = nil; return nil }
            return e
        case 7:   // X: tick or untick the selected photo
            guard let f = focused, asset(f) != nil else { return e }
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
