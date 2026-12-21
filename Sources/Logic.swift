// Pure logic: tags, grouping, best pick, junk rules. Only Foundation, no Apple-only frameworks.
import Foundation

/// Localised text. The code holds English; zh-Hans.lproj/Localizable.strings holds the Chinese.
func L(_ key: String) -> String { NSLocalizedString(key, comment: "") }

/// Localised text with values: LF("%ld photos", n). Use %ld for Int, %lld for Int64, %@ for String.
func LF(_ key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, comment: ""), arguments: args)
}

// MARK: - Tag dictionary

enum TagKind: Int, Comparable {
    case keep = 0       // green: why this one is kept
    case protect        // blue: protected (favourite, edited, in album, hidden)
    case delete         // red: why deleting is suggested
    case review         // orange: worth a look, not ticked by default
    case sensitive      // purple: contains ID/card numbers, suggest hiding instead
    static func < (a: TagKind, b: TagKind) -> Bool { a.rawValue < b.rawValue }
}

enum Tag: String, CaseIterable, Hashable {
    // The raw value is the English label; Chinese comes from zh-Hans.lproj/Localizable.strings.
    case best = "Best"
    case userPick = "Your pick"
    case closeCall = "Needs your pick"
    case favorite = "Favourite"
    case edited = "Edited"
    case inAlbum = "In an album"
    case hidden = "Hidden"
    case exactDuplicate = "Exact duplicate"
    case nearDuplicate = "Near duplicate"
    case burst = "Burst similar"
    case blurrier = "Blurrier"
    case worseExposure = "Worse exposure"
    case worseFace = "Worse face"
    case lowerScore = "Lower score"
    case lowerResolution = "Lower resolution"
    case closedEyes = "Closed eyes"
    case screenshot = "Screenshot"
    case textPhoto = "Text photo"
    case receipt = "Receipt"
    case tempInfo = "Temporary info"
    case tooDark = "Too dark"
    case tooBright = "Overexposed"
    case veryBlurry = "Very blurry"
    case utility = "Utility photo"
    case idNumber = "ID or card number"

    /// The tag as shown, in the language of the Mac.
    var label: String { L(rawValue) }

    var kind: TagKind {
        switch self {
        case .best, .userPick: return .keep
        case .favorite, .edited, .inAlbum, .hidden: return .protect
        case .utility, .closeCall: return .review
        case .idNumber: return .sensitive
        default: return .delete
        }
    }

    /// One short line shown on hover, so the tag stays short on the card.
    var help: String {
        switch self {
        case .best: return L("The best photo of this group overall")
        case .userPick: return L("You pressed “Keep this one”")
        case .closeCall: return L("The two ranking methods disagree, or the photos are too close to call, so nothing is ticked. Press “Keep this one” on the photo you want")
        case .favorite: return L("You marked it as a favourite in Photos")
        case .edited: return L("You edited it in Photos")
        case .inAlbum: return L("In an album (including albums apps create on their own). Shown only; it does not stop ticking")
        case .hidden: return L("You hid it")
        case .exactDuplicate: return L("Identical to the kept photo")
        case .nearDuplicate: return L("Almost identical to the kept photo")
        case .burst: return L("Same scene shot in a burst; the kept photo is better")
        case .blurrier: return L("Blurrier than the kept photo")
        case .worseExposure: return L("Darker or brighter than the kept photo")
        case .worseFace: return L("Faces less sharp or a worse expression than in the kept photo")
        case .lowerScore: return L("Lower aesthetics score than the kept photo")
        case .lowerResolution: return L("Lower resolution than the kept photo")
        case .closedEyes: return L("Someone has their eyes closed; the kept photo has none closed")
        case .screenshot: return L("A screen capture")
        case .textPhoto: return L("Mostly text")
        case .receipt: return L("A receipt, invoice or bill was recognised")
        case .tempInfo: return L("Temporary info was recognised: pickup code, parking spot, boarding gate and the like")
        case .tooDark: return L("Almost completely black")
        case .tooBright: return L("Large overexposed areas")
        case .veryBlurry: return L("Very blurry")
        case .utility: return L("The system sees it as a record shot (document, whiteboard, object and so on)")
        case .idNumber: return L("An ID or bank card number was recognised; hiding it is suggested instead of deleting")
        }
    }
}

// MARK: - Per-photo features (filled by the analyzer)

struct PhotoFeatures {
    var id: String                 // PHAsset.localIdentifier
    var date: Date?
    var pixelWidth: Int
    var pixelHeight: Int
    var fileSize: Int64            // bytes, 0 if unknown
    var isScreenshot: Bool
    var isFavorite: Bool
    var isEdited: Bool
    var inUserAlbum: Bool
    var isHidden: Bool
    var analysed: Bool = false     // false: no local preview could be read
    var aesthetics: Float?         // Vision overall score, -1...1
    var isUtility: Bool = false    // Vision aesthetics isUtility
    var faceQuality: Float?        // best face capture quality 0...1, nil = no face
    var faceCount: Int = 0
    var sharpness: Double = 0      // variance of Laplacian on a 256px grey image
    var brightness: Double = 0.5   // mean 0...1
    var darkFraction: Double = 0   // share of pixels < 0.06
    var brightFraction: Double = 0 // share of pixels > 0.96
    var textArea: Double = 0       // share of the frame covered by text boxes
    var text: String = ""
    var dHash: UInt64 = 0
    var subjectSharpness: Double?  // sharpness of the faces or the main subject only, nil = whole frame
    var facesWithEyes = 0          // faces big enough to judge the eyes
    var eyesClosed = 0             // of those, faces with closed eyes
    var isBurstPick = false        // the photo the camera or you picked from a burst
    var userKept = false           // you pressed "keep this one" in its group

    /// Favourites, edited and hidden photos are never ticked automatically. Being in an album is only shown,
    /// because many apps put photos in albums on their own (WeChat and others).
    var protected: Bool { isFavorite || isEdited || isHidden }
    var protectTags: [Tag] {
        var t: [Tag] = []
        if isFavorite { t.append(.favorite) }
        if isEdited { t.append(.edited) }
        if inUserAlbum { t.append(.inAlbum) }
        if isHidden { t.append(.hidden) }
        return t
    }
    var pixels: Int { pixelWidth * pixelHeight }
}

/// The part of PhotoFeatures that comes from looking at the picture. Saved in the local cache so a photo
/// is only analysed again when it changes. Album, favourite and hidden state are read fresh every scan.
struct VisionPart: Codable {
    var analysed: Bool
    var ocrDone: Bool
    var aesthetics: Float?
    var isUtility: Bool
    var faceQuality: Float?
    var faceCount: Int
    var sharpness: Double
    var brightness: Double
    var darkFraction: Double
    var brightFraction: Double
    var textArea: Double
    var text: String
    var dHash: UInt64
    var subjectSharpness: Double?
    var facesWithEyes: Int
    var eyesClosed: Int

    init(_ f: PhotoFeatures, ocrDone: Bool) {
        analysed = f.analysed; self.ocrDone = ocrDone
        aesthetics = f.aesthetics; isUtility = f.isUtility
        faceQuality = f.faceQuality; faceCount = f.faceCount
        sharpness = f.sharpness; brightness = f.brightness
        darkFraction = f.darkFraction; brightFraction = f.brightFraction
        textArea = f.textArea; text = f.text; dHash = f.dHash
        subjectSharpness = f.subjectSharpness; facesWithEyes = f.facesWithEyes; eyesClosed = f.eyesClosed
    }

    func apply(to f: inout PhotoFeatures) {
        f.analysed = analysed
        f.aesthetics = aesthetics; f.isUtility = isUtility
        f.faceQuality = faceQuality; f.faceCount = faceCount
        f.sharpness = sharpness; f.brightness = brightness
        f.darkFraction = darkFraction; f.brightFraction = brightFraction
        f.textArea = textArea; f.text = text; f.dHash = dHash
        f.subjectSharpness = subjectSharpness; f.facesWithEyes = facesWithEyes; f.eyesClosed = eyesClosed
    }
}

// MARK: - Results

enum Suggestion { case keep, delete, review, hide, none }

struct Verdict {
    var suggestion: Suggestion
    var tags: [Tag]
    /// ticked by default: only suggested deletions of unprotected photos
    var preselected: Bool { suggestion == .delete }
}

struct SimilarGroup: Identifiable {
    let id: String               // id of the best photo
    var members: [String]        // best first
    /// true: both ranking methods agree and the gap is clear, the rest are ticked.
    /// false: "needs your pick", nothing is ticked until you choose.
    var confident: Bool
    var bestID: String { members[0] }
}

struct Analysis {
    var groups: [SimilarGroup] = []
    var verdicts: [String: Verdict] = [:]
    /// junk category -> photo ids (photos not in a similar group)
    var junk: [Tag: [String]] = [:]
    /// similar groups not listed because every photo except the kept one is a favourite, edited or hidden
    var skippedGroups = 0
}

// MARK: - Rules (one place for every number)

struct Rules {
    var windowSeconds: Double = 180     // burst gap: a longer gap between two photos starts a new segment
    var distance: Float = 0.5           // feature-print distance threshold (smaller = stricter)
    var nearDuplicate: Float = 0.2
    var blurryRatio = 0.6               // sharper photo has at least 1/0.6 x the sharpness
    var veryBlurry = 40.0               // absolute Laplacian variance
    var darkMean = 0.08, darkShare = 0.85
    var brightShare = 0.6
    var textPhotoArea = 0.18, textReviewArea = 0.08
    var maxBlock = 120                  // split very long bursts so grouping stays fast
    var eyesClosedRatio = 0.18          // eye height / eye width below this counts as closed
    var confidentGap = 0.08             // best must lead the runner-up by this much (0...1 scale)
    var personal: [Double] = []         // weights learned from your choices (Personal), empty = none
}

// MARK: - Image metrics on a grey buffer (values 0...255, row-major)

enum Metrics {
    static func sharpness(_ g: [UInt8], width w: Int, height h: Int) -> Double {
        guard w > 2, h > 2 else { return 0 }
        var sum = 0.0, sum2 = 0.0, n = 0.0
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let c = Double(g[y * w + x])
                let lap = Double(g[(y - 1) * w + x]) + Double(g[(y + 1) * w + x])
                    + Double(g[y * w + x - 1]) + Double(g[y * w + x + 1]) - 4 * c
                sum += lap; sum2 += lap * lap; n += 1
            }
        }
        let mean = sum / n
        return sum2 / n - mean * mean
    }

    static func exposure(_ g: [UInt8]) -> (mean: Double, dark: Double, bright: Double) {
        guard !g.isEmpty else { return (0.5, 0, 0) }
        var s = 0, d = 0, b = 0
        for v in g {
            s += Int(v)
            if v < 15 { d += 1 }
            if v > 245 { b += 1 }
        }
        let n = Double(g.count)
        return (Double(s) / n / 255, Double(d) / n, Double(b) / n)
    }

    /// 64-bit difference hash from a 9x8 grey thumbnail.
    static func dHash(_ g9x8: [UInt8]) -> UInt64 {
        guard g9x8.count == 72 else { return 0 }
        var h: UInt64 = 0
        for y in 0..<8 {
            for x in 0..<8 {
                h <<= 1
                if g9x8[y * 9 + x] > g9x8[y * 9 + x + 1] { h |= 1 }
            }
        }
        return h
    }
}

// MARK: - Text rules

enum TextRules {
    static let receipt = ["合计", "总计", "小计", "实收", "应付", "发票", "收据", "小票", "账单", "TOTAL", "SUBTOTAL", "RECEIPT", "INVOICE", "GST", "TAX"]
    static let temp = ["取件码", "取餐码", "验证码", "车位", "停车", "登机口", "座位", "柜号", "提货码", "GATE", "SEAT", "PARKING", "LEVEL"]

    static func has(_ text: String, _ words: [String]) -> Bool {
        let up = text.uppercased()
        return words.contains { up.contains($0.uppercased()) }
    }

    static func hasIDNumber(_ text: String) -> Bool {
        let compact = text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "-", with: "")
        let patterns = ["[1-9][0-9]{16}[0-9Xx]",      // China ID
                        "[STFGM][0-9]{7}[A-Z]",          // Singapore NRIC/FIN
                        "[0-9]{16,19}"]                   // card numbers
        for p in patterns where compact.range(of: p, options: .regularExpression) != nil {
            if p == "[0-9]{16,19}" {
                // card numbers must pass the Luhn check, so long order numbers don't count
                if let r = compact.range(of: p, options: .regularExpression), luhn(String(compact[r])) { return true }
                continue
            }
            return true
        }
        return false
    }

    static func luhn(_ s: String) -> Bool {
        var sum = 0
        for (i, ch) in s.reversed().enumerated() {
            guard var d = ch.wholeNumberValue else { return false }
            if i % 2 == 1 { d *= 2; if d > 9 { d -= 9 } }
            sum += d
        }
        return sum % 10 == 0
    }
}

// MARK: - Grouping and decisions

enum Analyzer {
    /// distance(a, b) is supplied by the caller (Vision feature prints); nil = not comparable.
    static func run(_ photos: [PhotoFeatures], rules: Rules,
                    distance: (String, String) -> Float?) -> Analysis {
        let ok = photos.filter { $0.analysed }
        // screenshots go to their own category instead of being grouped as similar photos
        let groupable = ok.filter { !$0.isScreenshot }
        let byID = Dictionary(ok.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var out = Analysis()

        // 1. similar groups inside time blocks
        let dated = groupable.filter { $0.date != nil }.sorted { $0.date! < $1.date! }
        var blocks: [[PhotoFeatures]] = []
        var cur: [PhotoFeatures] = []
        for p in dated {
            if let last = cur.last, p.date!.timeIntervalSince(last.date!) > rules.windowSeconds || cur.count >= rules.maxBlock {
                blocks.append(cur); cur = []
            }
            cur.append(p)
        }
        if !cur.isEmpty { blocks.append(cur) }

        var grouped = Set<String>()
        for b in blocks where b.count > 1 {
            for cluster in cluster(b.map { $0.id }, threshold: rules.distance, distance: distance) where cluster.count > 1 {
                let members = cluster.compactMap { byID[$0] }
                let r = rank(members, rules: rules)
                var confident = r.confident
                // near-identical copies: which one stays hardly matters, so this is never a hard call
                if r.order.dropFirst().allSatisfy({ (distance($0.id, r.best.id) ?? 1) < rules.nearDuplicate }) { confident = true }
                add(r.best, rest: Array(r.order.dropFirst()), confident: confident, to: &out, grouped: &grouped) { p in
                    compare(p, to: r.best, rules: rules, distance: distance(p.id, r.best.id))
                }
            }
        }

        // 2. exact duplicates anywhere in the library (same dHash and same aspect ratio)
        var byHash: [UInt64: [PhotoFeatures]] = [:]
        for p in groupable where p.dHash != 0 && !grouped.contains(p.id) { byHash[p.dHash, default: []].append(p) }
        for (_, same) in byHash where same.count > 1 {
            let best = same.first(where: { $0.userKept })
                ?? same.max { a, b in (a.protected ? 1 : 0, a.pixels, a.fileSize) < (b.protected ? 1 : 0, b.pixels, b.fileSize) }!
            let rest = same.filter { $0.id != best.id }
            add(best, rest: rest, confident: true, to: &out, grouped: &grouped) { p in
                var tags: [Tag] = [.exactDuplicate]
                if p.pixels < best.pixels { tags.append(.lowerResolution) }
                return tags
            }
        }
        out.groups.sort { (byID[$0.bestID]?.date ?? .distantPast) > (byID[$1.bestID]?.date ?? .distantPast) }

        // 3. single-photo rules for everything else (photos without a preview only get the screenshot rule)
        for p in photos where !grouped.contains(p.id) {
            guard let j = junk(p, rules: rules) else { continue }
            out.verdicts[p.id] = j.1
            out.junk[j.0, default: []].append(p.id)
        }
        return out
    }

    /// Average-linkage agglomerative clustering on a small block.
    static func cluster(_ ids: [String], threshold: Float, distance: (String, String) -> Float?) -> [[String]] {
        let n = ids.count
        var d = Array(repeating: Array(repeating: Float.infinity, count: n), count: n)
        for i in 0..<n { for j in (i + 1)..<n {
            let v = distance(ids[i], ids[j]) ?? .infinity
            d[i][j] = v; d[j][i] = v
        } }
        var clusters: [[Int]] = (0..<n).map { [$0] }
        while clusters.count > 1 {
            var bestPair = (0, 0), bestVal = Float.infinity
            for a in 0..<clusters.count {
                for b in (a + 1)..<clusters.count {
                    var s: Float = 0
                    var finite = true
                    for i in clusters[a] { for j in clusters[b] {
                        if !d[i][j].isFinite { finite = false }
                        s += d[i][j]
                    } }
                    guard finite else { continue }
                    let avg = s / Float(clusters[a].count * clusters[b].count)
                    if avg < bestVal { bestVal = avg; bestPair = (a, b) }
                }
            }
            if bestVal > threshold { break }
            clusters[bestPair.0] += clusters[bestPair.1]
            clusters.remove(at: bestPair.1)
        }
        return clusters.map { $0.sorted().map { ids[$0] } }
    }

    /// Adds one group. A group is listed only if at least one photo besides the kept one may be deleted;
    /// otherwise it is counted in skippedGroups and left out, so no listed group ends up with nothing to do.
    static func add(_ best: PhotoFeatures, rest: [PhotoFeatures], confident: Bool,
                    to out: inout Analysis, grouped: inout Set<String>, reasons: (PhotoFeatures) -> [Tag]) {
        grouped.insert(best.id)
        for p in rest { grouped.insert(p.id) }
        guard rest.contains(where: { !$0.protected }) else {
            out.skippedGroups += 1
            out.verdicts[best.id] = nil
            for p in rest { out.verdicts[p.id] = nil }
            return
        }
        var keepTags: [Tag] = [best.userKept ? .userPick : .best]
        if !confident { keepTags.append(.closeCall) }
        out.verdicts[best.id] = Verdict(suggestion: .keep, tags: keepTags + best.protectTags)
        for p in rest {
            let tags = reasons(p) + p.protectTags
            // protected photos and every photo of a "needs your pick" group wait for you; the rest are ticked
            out.verdicts[p.id] = Verdict(suggestion: (p.protected || !confident) ? .review : .delete, tags: tags)
        }
        out.groups.append(SimilarGroup(id: best.id, members: [best.id] + rest.map { $0.id }, confident: confident))
    }

    struct Ranking {
        var best: PhotoFeatures
        var order: [PhotoFeatures]   // best first
        var confident: Bool
    }

    /// Ranks a group twice and compares the two answers.
    /// Method A (technical): sharpness of the faces or main subject, exposure, face quality, eyes, resolution.
    /// Method B (judgement): Apple's aesthetics score, which is trained on people's choices, plus face quality and eyes.
    /// Every value is scaled within the group (worst 0, best 1), so a soft background or a dark scene
    /// does not count against a photo when the whole group looks like that.
    /// Confident = both methods pick the same photo and it leads the runner-up clearly.
    static func rank(_ members: [PhotoFeatures], rules: Rules) -> Ranking {
        func scaled(_ v: (PhotoFeatures) -> Double?) -> [String: Double] {
            let vals = members.compactMap { p in v(p).map { (p.id, $0) } }
            guard let lo = vals.map({ $0.1 }).min(), let hi = vals.map({ $0.1 }).max(), hi - lo > 1e-9 else {
                return Dictionary(vals.map { ($0.0, 0.5) }, uniquingKeysWith: { a, _ in a })
            }
            return Dictionary(vals.map { ($0.0, ($0.1 - lo) / (hi - lo)) }, uniquingKeysWith: { a, _ in a })
        }
        let sharp = scaled { log(1 + ($0.subjectSharpness ?? $0.sharpness)) }
        let expo = scaled { -(abs($0.brightness - 0.5) + $0.darkFraction + $0.brightFraction) }
        let anyFace = members.contains { $0.faceQuality != nil }
        let face: [String: Double] = anyFace ? scaled({ Double($0.faceQuality ?? 0) }) : [:]
        let res = scaled { log(Double(max($0.pixels, 1))) }
        let aes = scaled { p in p.aesthetics.map { Double($0) } }
        func eyes(_ p: PhotoFeatures) -> Double {
            p.facesWithEyes > 0 ? Double(p.eyesClosed) / Double(p.facesWithEyes) : 0
        }

        var a: [String: Double] = [:], b: [String: Double] = [:]
        for p in members {
            let f = face[p.id] ?? 0.5
            var ta = 1.0 * (sharp[p.id] ?? 0.5) + 0.6 * (expo[p.id] ?? 0.5) + 0.3 * (res[p.id] ?? 0.5) - 1.0 * eyes(p)
            var wa = 1.9
            if anyFace { ta += 0.8 * f; wa += 0.8 }
            if p.isBurstPick { ta += 0.2 }
            a[p.id] = ta / wa
            if let s = aes[p.id] {
                var tb = 1.0 * s - 1.0 * eyes(p)
                var wb = 1.0
                if anyFace { tb += 0.4 * f; wb += 0.4 }
                b[p.id] = tb / wb
            } else {
                b[p.id] = a[p.id]      // no aesthetics score: method B falls back to A
            }
        }
        // what you taught the app with "Keep this one", on top of the two methods
        let mine = rules.personal.isEmpty ? [:] : vectors(members)
        func personalTerm(_ p: PhotoFeatures) -> Double {
            guard let x = mine[p.id], x.count == rules.personal.count else { return 0 }
            return 0.5 * zip(rules.personal, x).reduce(0) { $0 + $1.0 * $1.1 } / Double(x.count)
        }
        func combined(_ p: PhotoFeatures) -> Double { ((a[p.id] ?? 0) + (b[p.id] ?? 0)) / 2 + personalTerm(p) }
        var order = members.sorted { combined($0) > combined($1) }

        // a photo you picked, then a favourite or edited photo, always stays
        if let mine = members.first(where: { $0.userKept }) {
            order.removeAll { $0.id == mine.id }; order.insert(mine, at: 0)
            return Ranking(best: mine, order: order, confident: true)
        }
        if let fav = order.first(where: { $0.isFavorite || $0.isEdited }) {
            order.removeAll { $0.id == fav.id }; order.insert(fav, at: 0)
            return Ranking(best: fav, order: order, confident: true)
        }
        let topA = members.max { (a[$0.id] ?? 0) < (a[$1.id] ?? 0) }!
        let topB = members.max { (b[$0.id] ?? 0) < (b[$1.id] ?? 0) }!
        let gap = order.count > 1 ? combined(order[0]) - combined(order[1]) : 1
        let confident = topA.id == topB.id && topA.id == order[0].id && gap >= rules.confidentGap
        return Ranking(best: order[0], order: order, confident: confident)
    }

    /// What the ranking looks at for each photo, scaled within the group (worst 0, best 1).
    /// Order: sharpness, exposure, faces, resolution, aesthetics, eyes open, camera's burst pick (see Personal).
    static func vectors(_ members: [PhotoFeatures]) -> [String: [Double]] {
        func scaled(_ v: (PhotoFeatures) -> Double?) -> [String: Double] {
            let vals = members.compactMap { p in v(p).map { (p.id, $0) } }
            guard let lo = vals.map({ $0.1 }).min(), let hi = vals.map({ $0.1 }).max(), hi - lo > 1e-9 else {
                return Dictionary(vals.map { ($0.0, 0.5) }, uniquingKeysWith: { a, _ in a })
            }
            return Dictionary(vals.map { ($0.0, ($0.1 - lo) / (hi - lo)) }, uniquingKeysWith: { a, _ in a })
        }
        let sharp = scaled { log(1 + ($0.subjectSharpness ?? $0.sharpness)) }
        let expo = scaled { -(abs($0.brightness - 0.5) + $0.darkFraction + $0.brightFraction) }
        let face = scaled { p in p.faceQuality.map { Double($0) } }
        let res = scaled { log(Double(max($0.pixels, 1))) }
        let aes = scaled { p in p.aesthetics.map { Double($0) } }
        var out: [String: [Double]] = [:]
        for p in members {
            let eyesOpen = p.facesWithEyes > 0 ? 1 - Double(p.eyesClosed) / Double(p.facesWithEyes) : 0.5
            out[p.id] = [sharp[p.id] ?? 0.5, expo[p.id] ?? 0.5, face[p.id] ?? 0.5, res[p.id] ?? 0.5,
                         aes[p.id] ?? 0.5, eyesOpen, p.isBurstPick ? 1 : 0]
        }
        return out
    }

    static func compare(_ p: PhotoFeatures, to best: PhotoFeatures, rules: Rules, distance: Float?) -> [Tag] {
        var t: [Tag] = []
        if p.dHash != 0 && p.dHash == best.dHash { t.append(.exactDuplicate) }
        else if let d = distance, d < rules.nearDuplicate { t.append(.nearDuplicate) }
        else { t.append(.burst) }
        let ps = p.subjectSharpness ?? p.sharpness, bs = best.subjectSharpness ?? best.sharpness
        if bs > 0 && ps < bs * rules.blurryRatio { t.append(.blurrier) }
        if p.eyesClosed > 0 && best.eyesClosed == 0 { t.append(.closedEyes) }
        let pe = abs(p.brightness - 0.5) + p.darkFraction + p.brightFraction
        let be = abs(best.brightness - 0.5) + best.darkFraction + best.brightFraction
        if pe > be + 0.15 { t.append(.worseExposure) }
        if let bf = best.faceQuality, let pf = p.faceQuality, pf < bf - 0.15 { t.append(.worseFace) }
        else if best.faceQuality != nil && p.faceQuality == nil && best.faceCount > 0 { t.append(.worseFace) }
        if let ba = best.aesthetics, let pa = p.aesthetics, pa < ba - 0.15 { t.append(.lowerScore) }
        if Double(p.pixels) < Double(best.pixels) * 0.7 { t.append(.lowerResolution) }
        return t
    }

    static func junk(_ p: PhotoFeatures, rules: Rules) -> (Tag, Verdict)? {
        func v(_ s: Suggestion, _ tags: [Tag]) -> Verdict {
            if p.protected && s == .delete { return Verdict(suggestion: .review, tags: tags + p.protectTags) }
            return Verdict(suggestion: s, tags: tags + (p.protected ? p.protectTags : []))
        }
        if TextRules.hasIDNumber(p.text) { return (.idNumber, Verdict(suggestion: .hide, tags: [.idNumber] + p.protectTags)) }
        if !p.analysed {
            return p.isScreenshot ? (.screenshot, v(.delete, [.screenshot])) : nil
        }
        if p.isScreenshot {
            var tags: [Tag] = [.screenshot]
            if TextRules.has(p.text, TextRules.receipt) { tags.append(.receipt) }
            if TextRules.has(p.text, TextRules.temp) { tags.append(.tempInfo) }
            return (.screenshot, v(.delete, tags))
        }
        if p.brightness < rules.darkMean && p.darkFraction > rules.darkShare { return (.tooDark, v(.delete, [.tooDark])) }
        if p.brightFraction > rules.brightShare { return (.tooBright, v(.delete, [.tooBright])) }
        if p.sharpness < rules.veryBlurry && p.faceCount == 0 { return (.veryBlurry, v(.delete, [.veryBlurry])) }
        if TextRules.has(p.text, TextRules.receipt) { return (.receipt, v(.delete, [.receipt])) }
        if TextRules.has(p.text, TextRules.temp) && p.faceCount == 0 { return (.tempInfo, v(.delete, [.tempInfo])) }
        if p.textArea >= rules.textPhotoArea && p.faceCount == 0 { return (.textPhoto, v(.delete, [.textPhoto])) }
        if p.textArea >= rules.textReviewArea && p.faceCount == 0 { return (.textPhoto, v(.review, [.textPhoto])) }
        if p.isUtility && p.faceCount == 0 { return (.utility, v(.review, [.utility])) }
        return nil
    }
}

// MARK: - Learning from your choices

/// Each time you press "Keep this one" on a photo the app did not pick, the weights move a little towards
/// what that photo is better at. Later groups then lean towards the kind of photo you keep.
/// It is a small perceptron on the differences between the two photos; nothing leaves the Mac.
struct Personal: Codable, Equatable {
    static let names = ["sharpness", "exposure", "faces", "resolution", "aesthetics", "eyes open", "burst pick"]
    static let rate = 0.1
    static let limit = 1.0

    var weights: [Double] = []      // empty until the first lesson
    var lessons = 0                 // how many of your choices it has learned from

    mutating func learn(chosen: [Double], over other: [Double]) {
        guard chosen.count == Personal.names.count, other.count == chosen.count else { return }
        if weights.count != chosen.count { weights = Array(repeating: 0, count: chosen.count) }
        let diff = zip(chosen, other).map { $0 - $1 }
        let margin = zip(weights, diff).reduce(0) { $0 + $1.0 * $1.1 }
        lessons += 1
        guard margin <= 0.05 else { return }          // already prefers your pick: nothing to change
        for i in weights.indices {
            weights[i] = min(Personal.limit, max(-Personal.limit, weights[i] + Personal.rate * diff[i]))
        }
    }

    /// The two things it has learned to weigh most, for the settings window. Empty before any lesson.
    var strongest: [String] {
        guard !weights.isEmpty else { return [] }
        return weights.indices.sorted { abs(weights[$0]) > abs(weights[$1]) }
            .prefix(2).filter { abs(weights[$0]) > 0.05 }.map { Personal.names[$0] }
    }
}
