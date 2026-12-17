import SwiftUI
import AppKit
import CryptoKit

// Nissan Tagging Prep (formerly Base Video Finder)
// Drop Nissan TV scripts (.docx) -> finds each script's base video in the assets folder
// (REF JOB # first, title as fallback), groups bases by car model, lays them out on a
// half-hour grid, COPIES them into <session>/Assets, creates one blank Pro Tools track per
// script (named with its ISCI), and imports the copies into Pro Tools at their timecodes,
// with every base's audio on one stereo track. Works in five steps. Fully offline.
//
// Note: no @State anywhere. With the macOS 27 SDK it is a macro that a plain swiftc build
// cannot load, so view state lives in Model (@Published) or @AppStorage.
//
// Safety rules (hard):
//  - Source files are opened read-only. Never moved, renamed, linked or modified.
//  - Copies are real byte copies (no clone/link), verified by SHA-256, never overwrite.

// MARK: - Data

struct ScriptInfo: Identifiable {
    let id = UUID()
    let url: URL
    var isci = ""
    var length = ""
    var title = ""
    var spot = ""
    var baseCode = ""
    var notes: [String] = []
    // College tag version: "INSERT TENNESSEE TAG - NIHQ3943320"
    var college = false
    var tagCode = ""   // NIHQ3943320
    var tagSchool = "" // TENNESSEE
    var name: String { url.lastPathComponent }
    var tagLabel: String { tagSchool.isEmpty ? tagCode : tagSchool.capitalized }
}

struct TrackName: Identifiable {
    let id = UUID()
    var name: String
    var created = false // already made in Pro Tools; skipped when a run is resumed
}

enum BaseStatus {
    case pending, found, multiple, guess, missing
    var label: String {
        switch self {
        case .pending: return "Choose assets folder"
        case .found: return "Found"
        case .multiple: return "Multiple - pick one"
        case .guess: return "Title guess - confirm"
        case .missing: return "Not found"
        }
    }
    var color: Color {
        switch self {
        case .found: return .green
        case .multiple, .guess: return .orange
        case .missing: return .red
        case .pending: return .secondary
        }
    }
}

struct Candidate: Hashable {
    let url: URL
    let score: Int // 0 for exact code matches
}

struct BaseItem: Identifiable {
    let id = UUID()
    let code: String
    var spot: String
    var lengths: [String]
    var scriptCount: Int
    var model: String
    var status: BaseStatus
    var candidates: [Candidate]
    var chosen: URL?
    var include: Bool
    var label: String      // what the lists show: "Rogue Comfortable :30 - NORO3792H"
    var markerName: String // the Pro Tools marker: "Rogue - Comfortable :30" (editable in step 5)
    var copyState = ""
    var copyOK = true
    var imported = false // video already placed in Pro Tools; keeps its slot on the grid when a run is resumed
    var audioDone = false // its audio is on the one audio track
    var trimDone = false // slate cut off up to the 2-pop
    var markerDone = false // marker added at picture start
    var importState = ""
    var importOK = true
    // Worked out from the file itself (step 5): where the clip goes so that picture lands on the mark.
    var planKey = ""  // file + mark this plan was made for
    var planOK = true // false when the clip would start before the session start
    var markTC = ""   // picture start, and where the marker goes
    var startTC = ""  // where the start of the file goes
    var trimTC = ""   // the 2-pop: everything before it is trimmed. Empty when there is nothing to trim.
    var planNote = ""
    var failNote = ""
    // College tags called for by scripts on this (17-13) base. Their audio goes under the base,
    // covering the last 7 or 5 seconds of the spot. A second school on the same base goes on a playlist.
    var tags: [CollegeTag] = []
    var college: Bool { !tags.isEmpty }
}

struct CollegeTag: Identifiable {
    let id = UUID()
    var code: String     // NIHQ3943320
    var school: String   // "Tennessee" (from the script, else the tag's folder)
    var status = BaseStatus.pending
    var candidates: [Candidate] = []
    var chosen: URL? = nil
    var copyState = ""
    var copyOK = true
    var tc = ""          // where the start of the tag goes
    var endTC = ""       // where it ends (the end of the spot)
    var note = ""
    var done = false     // audio placed
    var playlist = ""    // which playlist of the tag track it went on
    var name: String { !school.isEmpty ? school : (!code.isEmpty ? code : "College") }
}

// MARK: - Script parsing (reads the .docx header table with the system unzip, no dependencies)

enum Parser {
    static func rx(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p, options: []) }
    static func hits(_ re: NSRegularExpression, _ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s))
    }
    static func sub(_ s: String, _ r: NSRange) -> String {
        guard let rr = Range(r, in: s) else { return "" }
        return String(s[rr])
    }

    static let tokRx = rx(#"<w:t(?:\s[^>]*)?>([\s\S]*?)</w:t>|<w:tab/>|<w:br/>|</w:p>"#)
    static let rowRx = rx(#"<w:tr[ >][\s\S]*?</w:tr>"#)
    static let cellRx = rx(#"<w:tc>[\s\S]*?</w:tc>"#)
    static let codeRx = rx(#"[A-Z]{4}[0-9]{4}[A-Z]?"#)
    static let baseTagRx = rx(#"BASE\s*[:\-\u2013]?\s*([A-Z]{4}[0-9]{4}[A-Z]?)"#)
    // "INSERT TENNESSEE TAG - NIHQ3943320" (the code is optional)
    static let insertTagRx = rx(#"INSERT\s+(?:THE\s+)?([A-Z][A-Z0-9&.' ]*?)\s+(?:COLLEGE\s+|SCHOOL\s+)?TAG\b[ \t]*[-\u2013:]?[ \t]*([A-Z]{4}[0-9]{6,8}(?:R[0-9]+)?H?)?"#)
    static let tagCodeRx = rx(#"TAG\b[^\n]{0,12}?([A-Z]{4}[0-9]{6,8}(?:R[0-9]+)?H?)"#)
    // title ending "/Tennessee Tag"
    static let titleTagRx = rx(#"/\s*([A-Z][A-Z0-9&.' ]*?)\s+(?:COLLEGE\s+)?TAG\s*$"#)

    static func documentXML(_ url: URL) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-p", url.path, "word/document.xml"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    static func fragText(_ xml: String) -> String {
        var out = ""
        for m in hits(tokRx, xml) {
            let whole = sub(xml, m.range)
            if m.range(at: 1).location != NSNotFound {
                out += decode(sub(xml, m.range(at: 1)))
            } else if whole == "<w:tab/>" {
                out += " "
            } else {
                out += "\n"
            }
        }
        while out.contains("\n\n") { out = out.replacingOccurrences(of: "\n\n", with: "\n") }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // First table = header (ISCI CODE | value | CLIENT | value ...). Returns KEY -> value.
    static func headerFields(_ xml: String) -> [String: String] {
        guard let s = xml.range(of: "<w:tbl>"),
              let e = xml.range(of: "</w:tbl>", range: s.upperBound..<xml.endIndex) else { return [:] }
        let tbl = String(xml[s.upperBound..<e.lowerBound])
        var kv: [String: String] = [:]
        for r in hits(rowRx, tbl) {
            let row = sub(tbl, r.range)
            let cells = hits(cellRx, row).map { fragText(sub(row, $0.range)) }
            var i = 0
            while i + 1 < cells.count {
                let k = cells[i].replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces).uppercased()
                if !k.isEmpty { kv[k] = cells[i + 1] }
                i += 2
            }
        }
        return kv
    }

    // REF JOB # may be "NORO3792H" or "BASE: NORO3792H / INCENTIVE: NOSE3131H".
    static func pickBase(_ ref: String) -> (code: String, note: String?) {
        let up = ref.uppercased()
        if let m = hits(baseTagRx, up).first { return (sub(up, m.range(at: 1)), "BASE: tag used") }
        let all = hits(codeRx, up).map { sub(up, $0.range) }
        guard let first = all.first else { return ("", "No REF JOB # code") }
        return (first, all.count > 1 ? "Several codes in REF JOB #, used the first" : nil)
    }

    // "TVHD:30 MY26 Rogue - Comfortable: 26RGE|... 0-60 Select" -> "Rogue Comfortable"
    static func spotName(_ title: String) -> String {
        var t = title.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        t = t.replacingOccurrences(of: #"^(TVHD|TV|HD)\s*:?\s*[0-9]+\s*"#, with: "",
                                   options: [.regularExpression, .caseInsensitive])
        var head = t
        if let q = t.range(of: #"^.*?"[^"]+""#, options: .regularExpression) {
            head = String(t[q])
        } else if let sp = t.range(of: #"\s[-–]\s(?=MY[0-9]{2}|0%|[0-9]|\$|26[A-Z]{3})|:\s(?=26[A-Z]{3})"#,
                                   options: .regularExpression) {
            head = String(t[..<sp.lowerBound])
        }
        head = head.replacingOccurrences(of: #"^NISSAN\s+"#, with: "", options: [.regularExpression, .caseInsensitive])
        head = head.replacingOccurrences(of: #"\bMY[0-9]{2}\b"#, with: "", options: [.regularExpression, .caseInsensitive])
        head = head.replacingOccurrences(of: "\"", with: "")
            .replacingOccurrences(of: "\u{201C}", with: "")
            .replacingOccurrences(of: "\u{201D}", with: "")
        head = head.replacingOccurrences(of: #"\s*[-–:]\s*"#, with: " ", options: .regularExpression)
        head = head.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return head.trimmingCharacters(in: .whitespaces)
    }

    static func parse(_ url: URL) -> ScriptInfo {
        var s = ScriptInfo(url: url)
        guard let xml = documentXML(url) else { s.notes.append("Could not read this .docx"); return s }
        let kv = headerFields(xml)
        s.isci = (kv["ISCI CODE"] ?? "").components(separatedBy: .whitespacesAndNewlines).joined()
        if let m = hits(rx(#"[0-9]+"#), kv["LENGTH"] ?? "").first { s.length = ":" + sub(kv["LENGTH"] ?? "", m.range) }
        s.title = (kv["TITLE"] ?? "").replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        s.spot = spotName(s.title)
        let pick = pickBase(kv["REF JOB #"] ?? "")
        s.baseCode = pick.code
        if let n = pick.note { s.notes.append(n) }
        if s.isci.isEmpty { s.notes.append("No ISCI code") }
        findCollegeTag(&s, xml: xml)
        return s
    }

    // A college tag version says so ("College base", "CollegeTag" in the file name, "college tag") and/or
    // names the tag: "INSERT TENNESSEE TAG - NIHQ3943320". A geo tag ("USING NOMW0136H CHICAGO TAG")
    // or a dealer tag is not a college tag.
    static func findCollegeTag(_ s: inout ScriptInfo, xml: String) {
        let up = fragText(xml).uppercased()
        let upTitle = s.title.uppercased()
        var code = ""
        var school = ""
        if let m = hits(insertTagRx, up).first {
            school = sub(up, m.range(at: 1))
            if m.range(at: 2).location != NSNotFound { code = sub(up, m.range(at: 2)) }
        }
        if code.isEmpty, let m = hits(tagCodeRx, up).first { code = sub(up, m.range(at: 1)) }
        let notSchools = ["THE", "COLLEGE", "SCHOOL", "A", "NEW"]
        if notSchools.contains(school) { school = "" }
        if let m = hits(titleTagRx, upTitle).first, school.isEmpty {
            school = sub(upTitle, m.range(at: 1))
            if notSchools.contains(school) { school = "" }
        }
        let hay = (up + "\n" + upTitle + "\n" + s.url.deletingPathExtension().lastPathComponent.uppercased())
            .replacingOccurrences(of: "_", with: " ")
        let says = hay.range(of: #"\b(?:COLLEGE|SCHOOL)[\s\-]*(?:TAG|BASE|VERSION)S?\b"#, options: .regularExpression) != nil
        let named = !code.isEmpty && !school.isEmpty
        guard says || named else { return }
        s.college = true
        s.tagCode = code
        s.tagSchool = school.trimmingCharacters(in: .whitespaces)
        if code.isEmpty && school.isEmpty { s.notes.append("College tag: which school is not clear") }
    }

    // Files and/or folders in; .docx out. Skips hidden files and Word temp files.
    static func collectDocx(_ urls: [URL]) -> [URL] {
        var out: [URL] = []
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                if let en = fm.enumerator(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for case let f as URL in en { out.append(f) }
                }
            } else {
                out.append(u)
            }
        }
        let docs = out.filter { $0.pathExtension.lowercased() == "docx" && !$0.lastPathComponent.hasPrefix("~$") }
        return docs.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

// MARK: - Finding base videos (read-only)

enum Finder {
    static let videoExt: Set<String> = ["mov", "mp4", "m4v", "mxf", "avi"]

    static func scan(root: URL) -> [URL] {
        var out: [URL] = []
        guard let en = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        for case let u as URL in en where videoExt.contains(u.pathExtension.lowercased()) { out.append(u) }
        return out
    }

    // "MY26", punctuation and case don't matter: "Rogue Comfortable" ~ "RogueMY26_Comfortable"
    static func squash(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: #"my[0-9]{2}"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "", options: .regularExpression)
    }

    // :30 = 23-07sec broadcast, :15 = 12-03sec broadcast
    static let lengthPatterns: [String: [String]] = [
        ":30": ["23-07sec", "_30sec", "30sec"],
        ":15": ["12-03sec", "_15sec", "15sec"],
        ":60": ["_60sec", "60sec"],
    ]

    static func titleScore(_ file: URL, spot: String, length: String) -> Double {
        var spotKey = squash(spot)
        for p in ["multiline", "nissan"] where spotKey.hasPrefix(p) { spotKey.removeFirst(p.count) }
        guard !spotKey.isEmpty else { return 0 }
        let name = file.lastPathComponent.lowercased()
        let nameKey = squash(name)
        var score: Double
        if nameKey.contains(spotKey) {
            score = 1
        } else {
            let words = Set(spot.lowercased().replacingOccurrences(of: #"my[0-9]{2}"#, with: "", options: .regularExpression)
                .components(separatedBy: CharacterSet.alphanumerics.inverted).filter { $0.count > 2 })
            let hit = words.filter { nameKey.contains($0) }.count
            score = words.isEmpty ? 0 : Double(hit) / Double(words.count) * 0.8
        }
        if let pats = lengthPatterns[length] { score *= pats.contains(where: { name.contains($0) }) ? 1 : 0.4 }
        if name.contains("broadcastmix") { score *= 1.05 }
        for bad in ["generic", "webmix", "taggable", "csptag", "9x16", "4x5", "1x1"] where name.contains(bad) { score *= 0.6; break }
        return score
    }

    static func candidates(code: String, spot: String, length: String, in files: [URL]) -> (BaseStatus, [Candidate]) {
        let c = code.lowercased()
        var exact = files.filter { $0.lastPathComponent.lowercased().contains(c) }
        if !exact.isEmpty {
            exact.sort { a, b in
                let am = a.pathExtension.lowercased() == "mov", bm = b.pathExtension.lowercased() == "mov"
                if am != bm { return am }
                return a.path.count < b.path.count
            }
            return (exact.count == 1 ? .found : .multiple, exact.map { Candidate(url: $0, score: 0) })
        }
        let scored = files.map { ($0, titleScore($0, spot: spot, length: length)) }
            .filter { $0.1 >= 0.4 }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.lastPathComponent.lowercased().contains("broadcastmix") && !b.0.lastPathComponent.lowercased().contains("broadcastmix")
            }
            .prefix(6)
        if scored.isEmpty { return (.missing, []) }
        return (.guess, scored.map { Candidate(url: $0.0, score: min(100, Int($0.1 * 100))) })
    }

    // College tags live in ".../NCAA COLLEGE TAGS 7s 5s/Base Video/<School>/". Old versions sit in "old",
    // "Do_NOT_USE" or year folders ("Generic/2024") and are never offered.
    static func isCollegeTagFile(_ u: URL) -> Bool {
        let parts = u.deletingLastPathComponent().pathComponents.map { $0.lowercased() }
        guard parts.contains(where: { $0.contains("college tags") }) else { return false }
        for p in parts {
            let plain = p.replacingOccurrences(of: "_", with: " ")
            if plain == "old" || plain.contains("do not use") || plain.hasPrefix("old ") { return false }
            if p.count == 4 && Int(p) != nil { return false }
        }
        return true
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !["university", "of", "the", "college", "tag", "tvtag"].contains($0) }
    }

    // The tag's own length, from its name: "_07" = 7 seconds, "_05" = 5 seconds. 0 if the name doesn't say.
    static func tagSeconds(_ u: URL) -> Int {
        let n = u.deletingPathExtension().lastPathComponent
        if n.range(of: #"(?<![0-9])07(?![0-9])"#, options: .regularExpression) != nil { return 7 }
        if n.range(of: #"(?<![0-9])05(?![0-9])"#, options: .regularExpression) != nil { return 5 }
        return 0
    }

    static func tagCandidates(code: String, school: String, length: String, in files: [URL]) -> (BaseStatus, [Candidate]) {
        let pool = files.filter { isCollegeTagFile($0) }
        if pool.isEmpty { return (.missing, []) }
        let schoolWords = words(school)
        func schoolMatch(_ u: URL) -> Bool {
            let have = words(u.deletingLastPathComponent().lastPathComponent + " " + u.deletingPathExtension().lastPathComponent)
            return !schoolWords.isEmpty && schoolWords.allSatisfy { w in have.contains { $0 == w || (w.count >= 3 && $0.hasPrefix(w)) } }
        }
        // Words in the school's folder name that the script didn't say: "Tennessee State" has one more than "Tennessee".
        func extra(_ u: URL) -> Int {
            words(u.deletingLastPathComponent().lastPathComponent).filter { f in
                !schoolWords.contains { $0 == f || ($0.count >= 3 && f.hasPrefix($0)) }
            }.count
        }
        // 7-second tag for a :30, 5-second for a :15
        let want = length == ":15" ? 5 : 7
        func rank(_ list: [URL]) -> [URL] {
            list.sorted { a, b in
                let ae = extra(a), be = extra(b)
                if ae != be { return ae < be }
                let aw = tagSeconds(a) == want, bw = tagSeconds(b) == want
                if aw != bw { return aw }
                let am = a.pathExtension.lowercased() == "mov", bm = b.pathExtension.lowercased() == "mov"
                if am != bm { return am }
                let ab = a.path.lowercased().contains("/base video/"), bb = b.path.lowercased().contains("/base video/")
                if ab != bb { return ab }
                return a.path.count < b.path.count
            }
        }
        if !code.isEmpty {
            let c = code.lowercased()
            var exact = pool.filter { $0.lastPathComponent.lowercased().contains(c) }
            if exact.count > 1 {
                let bySchool = exact.filter { schoolMatch($0) }
                if !bySchool.isEmpty { exact = bySchool }
            }
            if exact.count > 1 {
                // the same code on the 5- and 7-second versions: the spot's length decides
                let byLength = exact.filter { tagSeconds($0) == want }
                if byLength.count == 1 { exact = byLength }
            }
            if !exact.isEmpty {
                return (exact.count == 1 ? .found : .multiple, rank(exact).map { Candidate(url: $0, score: 0) })
            }
        }
        // No code (or it wasn't found): the school's folder.
        let hits = pool.filter { schoolMatch($0) }
        if hits.isEmpty { return (.missing, []) }
        return (.guess, rank(hits).prefix(6).map { Candidate(url: $0, score: tagSeconds($0) == want ? 90 : 60) })
    }

    // "University of Tennessee" -> "Tennessee"
    static func schoolName(fromTag u: URL) -> String {
        var n = u.deletingLastPathComponent().lastPathComponent
        for p in ["University of ", "The "] where n.hasPrefix(p) { n.removeFirst(p.count) }
        for p in [" University", " College"] where n.hasSuffix(p) { n.removeLast(p.count) }
        return n
    }

    // Similar bases are kept together by car model, sections in alphabetical order (Armada before Rogue).
    static func model(from spot: String, title: String) -> String {
        let t = (spot.isEmpty ? title : spot).lowercased()
        if t.contains("lineup") || t.contains("multi") { return "Multi-Model" }
        if t.contains("heisman") { return "Heisman" }
        for m in ["Armada", "Frontier", "Kicks", "Pathfinder", "Murano", "Altima", "Ariya", "Titan", "Sentra", "Rogue"]
        where t.contains(m.lowercased()) { return m }
        let tl = title.lowercased()
        for m in ["Armada", "Frontier", "Kicks", "Pathfinder", "Murano", "Altima", "Ariya", "Titan", "Sentra", "Rogue"]
        where tl.contains(m.lowercased()) { return m }
        return "Other"
    }
}

// MARK: - Copy into session (COPY ONLY)

struct CopyError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Copier {
    static let chunk = 8 * 1024 * 1024

    static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while true {
            let d: Data = autoreleasepool { h.readData(ofLength: chunk) }
            if d.isEmpty { break }
            hasher.update(data: d)
        }
        return hex(hasher.finalize())
    }

    // Real byte copy: read-only source handle -> new file. Returns the source hash.
    static func streamCopy(src: URL, to dest: URL) throws -> String {
        guard FileManager.default.createFile(atPath: dest.path, contents: nil) else {
            throw CopyError(message: "Could not create \(dest.lastPathComponent)")
        }
        let r = try FileHandle(forReadingFrom: src)
        let w = try FileHandle(forWritingTo: dest)
        defer { try? r.close(); try? w.close() }
        var hasher = SHA256()
        while true {
            let d: Data = autoreleasepool { r.readData(ofLength: chunk) }
            if d.isEmpty { break }
            hasher.update(data: d)
            try w.write(contentsOf: d)
        }
        return hex(hasher.finalize())
    }

    static func size(_ u: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? -1
    }

    // Returns (ok, message)
    static func copy(src: URL, sessionDir: URL) -> (Bool, String) {
        let fm = FileManager.default
        let assets = SessionPaths.assetsDir(sessionDir)
        let dest = assets.appendingPathComponent(src.lastPathComponent)
        do {
            guard fm.fileExists(atPath: src.path) else { throw CopyError(message: "Source file is missing") }
            if !fm.fileExists(atPath: assets.path) { try fm.createDirectory(at: assets, withIntermediateDirectories: false) }
            if fm.fileExists(atPath: dest.path) {
                if dest.resolvingSymlinksInPath() == src.resolvingSymlinksInPath() {
                    throw CopyError(message: "Source is already the session copy")
                }
                if size(src) == size(dest), try sha256(src) == sha256(dest) { return (true, "Already in Assets") }
                return (false, "A different file with this name is already in Assets. Nothing changed.")
            }
            let part = assets.appendingPathComponent(src.lastPathComponent + ".partial")
            if fm.fileExists(atPath: part.path) { try fm.removeItem(at: part) } // our own leftover
            do {
                let srcHash = try streamCopy(src: src, to: part)
                if size(part) != size(src) { throw CopyError(message: "Size mismatch after copy") }
                if try sha256(part) != srcHash { throw CopyError(message: "Checksum mismatch after copy") }
                try fm.moveItem(at: part, to: dest) // rename inside Assets only
            } catch {
                try? fm.removeItem(at: part)
                throw error
            }
            return (true, "Copied")
        } catch {
            return (false, error.localizedDescription)
        }
    }
}

// MARK: - Session paths

enum SessionPaths {
    // Reuse an existing Assets folder whatever its capitalisation (e.g. "ASSETS"); otherwise "Assets".
    static func assetsDir(_ session: URL) -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: session.path)) ?? []
        let existing = names.first { $0.lowercased() == "assets" }
        return session.appendingPathComponent(existing ?? "Assets", isDirectory: true)
    }
}

// MARK: - Pro Tools control
//
// Key commands. The first two were checked on Pro Tools itself (TEST session):
//   Click the Main Counter, type 8 digits HHMMSSFF, Return  -> cursor goes to that timecode.
//     Digits shift in from the right, so all 8 are always typed (a period would insert "00").
//   Option+Shift+Command+I                                   -> File > Import > Video...
// Standard macOS file-picker behaviour, not yet run against Pro Tools' picker:
//   Shift+Command+G, paste the path, Return, Return          -> jump to the file and open it.
// Every step waits for the window it expects and stops with a reason if Pro Tools shows anything else.

struct PTError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum PT {
    static let bundleID = "com.avid.ProTools"

    static func onMain<T>(_ work: () -> T) -> T {
        if Thread.isMainThread { return work() }
        return DispatchQueue.main.sync(execute: work)
    }

    static func running() -> NSRunningApplication? {
        onMain { NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID } }
    }

    static func isFront() -> Bool {
        onMain { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID }
    }

    static func activate() {
        onMain { _ = running()?.activate(options: [.activateAllWindows]) }
    }

    // MARK: Accessibility helpers

    static func axApp() -> AXUIElement? {
        guard let a = running() else { return nil }
        return AXUIElementCreateApplication(a.processIdentifier)
    }

    static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v
    }

    static func str(_ el: AXUIElement, _ name: String) -> String { (attr(el, name) as? String) ?? "" }

    static func kids(_ el: AXUIElement) -> [AXUIElement] { (attr(el, "AXChildren") as? [AXUIElement]) ?? [] }

    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? {
        guard let v = attr(el, name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func windows() -> [AXUIElement] {
        guard let a = axApp() else { return [] }
        return (attr(a, "AXWindows") as? [AXUIElement]) ?? []
    }

    static func window(titled t: String) -> AXUIElement? { windows().first { str($0, "AXTitle") == t } }

    static func editWindow() -> AXUIElement? { windows().first { str($0, "AXTitle").hasPrefix("Edit:") } }

    static func frontTitle() -> String {
        guard let a = axApp(), let w = element(a, "AXFocusedWindow") else { return "" }
        return str(w, "AXTitle")
    }

    // Breadth-first search for a control by role and (optionally) its name.
    static func find(_ root: AXUIElement, role: String, named: String? = nil, limit: Int = 4000) -> AXUIElement? {
        var queue = [root]
        var i = 0
        while i < queue.count && i < limit {
            let el = queue[i]
            i += 1
            if str(el, "AXRole") == role {
                if let n = named {
                    if str(el, "AXTitle") == n || str(el, "AXDescription") == n { return el }
                } else {
                    return el
                }
            }
            queue.append(contentsOf: kids(el))
        }
        return nil
    }

    static func isOn(_ el: AXUIElement) -> Bool? {
        guard let v = attr(el, "AXValue") else { return nil }
        if let n = v as? NSNumber { return n.intValue != 0 }
        if let s = v as? String { return s == "1" }
        return nil
    }

    static func isEnabled(_ el: AXUIElement) -> Bool {
        (attr(el, "AXEnabled") as? NSNumber)?.boolValue ?? true
    }

    static func press(_ el: AXUIElement) -> Bool {
        AXUIElementPerformAction(el, "AXPress" as CFString) == .success
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        guard let p = attr(el, "AXPosition"), let s = attr(el, "AXSize"),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &pt), AXValueGetValue(s as! AXValue, .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    static func pressMenu(_ path: [String]) -> Bool {
        guard let a = axApp(), var cur = element(a, "AXMenuBar") else { return false }
        for (i, name) in path.enumerated() {
            guard let item = kids(cur).first(where: { clean(str($0, "AXTitle")) == name }) else { return false }
            if i == path.count - 1 { return press(item) }
            guard let sub = kids(item).first else { return false }
            cur = sub
        }
        return false
    }

    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{2026}", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespaces)
    }

    // MARK: Input

    static func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }

    // Real number-row key codes, so Pro Tools sees the same keys as typing by hand.
    static let digitCodes: [Character: CGKeyCode] = [
        "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    ]

    static func typeDigits(_ s: String) {
        for ch in s {
            if let c = digitCodes[ch] {
                key(c)
                usleep(60000)
            }
        }
    }

    // Types any text (track names). Same method as PT Track Importer.
    static func typeText(_ text: String) {
        let src = CGEventSource(stateID: .hidSystemState)
        for ch in text {
            var u = Array(String(ch).utf16)
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: &u)
                e?.flags = []
                e?.post(tap: .cghidEventTap)
            }
            usleep(8000)
        }
    }

    static func click(at p: CGPoint) {
        let src = CGEventSource(stateID: .hidSystemState)
        for t in [CGEventType.leftMouseDown, CGEventType.leftMouseUp] {
            let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left)
            e?.post(tap: .cghidEventTap)
            usleep(50000)
        }
    }

    // Puts text on the clipboard, pastes it, then puts the previous clipboard text back.
    static func paste(_ text: String) {
        let old: String? = onMain { NSPasteboard.general.string(forType: .string) }
        onMain {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        Thread.sleep(forTimeInterval: 0.15)
        key(9, flags: .maskCommand) // Cmd+V
        Thread.sleep(forTimeInterval: 0.6)
        onMain {
            NSPasteboard.general.clearContents()
            if let o = old { NSPasteboard.general.setString(o, forType: .string) }
        }
    }

    static func wait(_ timeout: Double, step: Double = 0.2, until cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            Thread.sleep(forTimeInterval: step)
        }
        return cond()
    }

    // MARK: Steps

    // The 8 timecode digits Pro Tools currently shows for the edit cursor, if it can be read.
    static func cursorDigits(_ edit: AXUIElement) -> String? {
        for name in ["Edit Selection Start", "Main Counter"] {
            if let el = find(edit, role: "AXTextField", named: name) {
                let d = str(el, "AXValue").filter { $0.isNumber }
                if d.count == 8 { return d }
            }
        }
        return nil
    }

    static func pretty(_ digits: String) -> String {
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && i % 2 == 0 { out.append(":") }
            out.append(ch)
        }
        return out
    }

    static func moveCursor(to tc: String, in edit: AXUIElement, delay d: Double) throws {
        let digits = tc.filter { $0.isNumber }
        guard digits.count == 8 else { throw PTError(message: "Bad timecode \(tc)") }
        if let counter = find(edit, role: "AXTextField", named: "Main Counter"), let f = frame(counter) {
            click(at: CGPoint(x: f.midX, y: f.midY))
        } else {
            key(67) // keypad * selects the Main Counter
        }
        Thread.sleep(forTimeInterval: 0.2 + d)
        typeDigits(digits)
        Thread.sleep(forTimeInterval: d)
        key(36) // Return
        Thread.sleep(forTimeInterval: 0.3 + d)
        if let now = cursorDigits(edit), now != digits {
            throw PTError(message: "Cursor is at \(pretty(now)), not \(tc). Check Link Timeline and Edit Selection is on and nothing covers the Main Counter.")
        }
    }

    // Control+\ = New Playlist on the selected track(s). Pro Tools may ask for a name: the default is
    // accepted (the helper renames it). Throws if a dialog is still up afterwards.
    static func newPlaylist(delay d: Double) throws {
        guard isFront() else { throw PTError(message: "Pro Tools lost focus") }
        if let edit = editWindow() { _ = AXUIElementPerformAction(edit, "AXRaise" as CFString) }
        Thread.sleep(forTimeInterval: 0.3 + d)
        key(42, flags: .maskControl) // Control+\ (backslash)
        // A naming dialog: a window or sheet with an OK button.
        func dialog() -> AXUIElement? {
            guard let a = axApp(), let w = element(a, "AXFocusedWindow") else { return nil }
            if let sheet = find(w, role: "AXSheet", limit: 200), find(sheet, role: "AXButton", named: "OK", limit: 200) != nil { return sheet }
            if !isCalm(str(w, "AXTitle")) && find(w, role: "AXButton", named: "OK", limit: 200) != nil { return w }
            return nil
        }
        if wait(3, until: { dialog() != nil }), let w = dialog() {
            Thread.sleep(forTimeInterval: 0.3 + d)
            if let ok = find(w, role: "AXButton", named: "OK"), isEnabled(ok) { _ = press(ok) } else { key(36) }
            if !wait(4, until: { dialog() == nil }) {
                throw PTError(message: "Pro Tools is waiting on \"\(frontTitle())\" after New Playlist. Close it, then run the rest again.")
            }
        }
        Thread.sleep(forTimeInterval: 0.4 + d)
    }

    // Pro Tools is idle when the Edit window (or its Video window) has focus and no dialog is up.
    static func isCalm(_ front: String) -> Bool { front.hasPrefix("Edit:") || front == "Video" }

    // Moves the cursor to `tc` and imports `file` there. Throws a plain reason on any surprise.
    static func importVideo(file: URL, tc: String, withAudio: Bool, delay d: Double, cancelled: () -> Bool) throws {
        let lost = PTError(message: "Pro Tools lost focus")
        guard isFront() else { throw lost }
        guard let edit = editWindow() else { throw PTError(message: "No Edit window found in Pro Tools") }
        _ = AXUIElementPerformAction(edit, "AXRaise" as CFString)
        Thread.sleep(forTimeInterval: d)

        // 1. Cursor to the timecode
        try moveCursor(to: tc, in: edit, delay: d)
        guard isFront() else { throw lost }

        // 2. Import Video, then point the file picker at the session copy
        key(34, flags: [.maskCommand, .maskAlternate, .maskShift]) // Option+Shift+Cmd+I
        if !wait(4, until: { window(titled: "Open") != nil }) {
            if !pressMenu(["File", "Import", "Video"]) || !wait(4, until: { window(titled: "Open") != nil }) {
                throw PTError(message: "The Import Video file picker did not open")
            }
        }
        Thread.sleep(forTimeInterval: 0.5 + d)
        guard isFront() else { throw lost }
        key(5, flags: [.maskCommand, .maskShift]) // Shift+Cmd+G: Go to Folder
        Thread.sleep(forTimeInterval: 0.7 + d)
        paste(file.path)
        Thread.sleep(forTimeInterval: 0.3 + d)
        key(36) // Return: jump to the file

        // Return again opens it. Only press while the picker is still up and the options are not.
        var presses = 0
        while window(titled: "Video Import Options") == nil && presses < 3 {
            if wait(2.0 + d, until: { window(titled: "Video Import Options") != nil }) { break }
            if window(titled: "Open") == nil { break }
            guard isFront() else { throw lost }
            key(36)
            presses += 1
        }
        guard wait(8, until: { window(titled: "Video Import Options") != nil }),
              let opts = window(titled: "Video Import Options") else {
            throw PTError(message: "Video Import Options did not appear. Finish or cancel the file picker in Pro Tools.")
        }
        Thread.sleep(forTimeInterval: 0.2 + d)

        // 3. Check the options before accepting them
        if let pop = find(opts, role: "AXPopUpButton") {
            let shown = [str(pop, "AXTitle"), str(pop, "AXValue")].filter { !$0.isEmpty }
            if !shown.isEmpty && !shown.contains("Selection") {
                throw PTError(message: "In Video Import Options, set Location to Selection and click OK, then run the rest again.")
            }
        }
        if let main = find(opts, role: "AXRadioButton", named: "Main Video Track"), isEnabled(main), isOn(main) == false {
            _ = press(main)
        }
        for name in ["Remove existing video tracks", "Remove existing video clips", "Clear destination video track playlist"] {
            if let box = find(opts, role: "AXCheckBox", named: name), isEnabled(box), isOn(box) == true {
                _ = press(box)
                Thread.sleep(forTimeInterval: 0.2)
                if isOn(box) == true {
                    throw PTError(message: "Untick \"\(name)\" in Video Import Options, then run the rest again.")
                }
            }
        }
        if let audio = find(opts, role: "AXCheckBox", named: "Import audio from file"), isEnabled(audio),
           let on = isOn(audio), on != withAudio {
            _ = press(audio)
            Thread.sleep(forTimeInterval: 0.2)
        }
        if let ok = find(opts, role: "AXButton", named: "OK") { _ = press(ok) }
        if !wait(3, until: { window(titled: "Video Import Options") == nil }) {
            guard isFront() else { throw lost }
            key(36)
        }

        // 4. With audio, Pro Tools asks where to save it (defaults to the session's Audio Files): accept.
        //    Then wait until Pro Tools is back on the Edit window with no dialog up.
        var audioHandled: Date? = nil
        var retried = false
        var quietSince: Date? = nil
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            if cancelled() { throw PTError(message: "Cancelled") }
            if let panel = window(titled: "Open") {
                quietSince = nil
                if audioHandled == nil {
                    Thread.sleep(forTimeInterval: 0.5 + d)
                    var done = false
                    if let b = find(panel, role: "AXButton", named: "Open"), isEnabled(b) { done = press(b) }
                    if !done {
                        guard isFront() else { throw lost }
                        key(36)
                    }
                    audioHandled = Date()
                } else if let t = audioHandled, Date().timeIntervalSince(t) > 5 {
                    if retried { throw PTError(message: "The audio destination picker is still open. Click Open in Pro Tools, then run the rest again.") }
                    guard isFront() else { throw lost }
                    key(36)
                    retried = true
                    audioHandled = Date()
                }
            } else if window(titled: "Video Import Options") == nil && isCalm(frontTitle()) {
                if quietSince == nil { quietSince = Date() }
                let need = (withAudio && audioHandled == nil) ? 4.0 : 1.5
                if let q = quietSince, Date().timeIntervalSince(q) >= need { return }
            } else {
                quietSince = nil
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
        let front = frontTitle()
        throw PTError(message: "Pro Tools is waiting on " + (front.isEmpty ? "a dialog" : "\"\(front)\"") + ". Deal with it, then run the rest again.")
    }
}

// MARK: - Model

final class Model: ObservableObject {
    @Published var scripts: [ScriptInfo] = []
    @Published var items: [BaseItem] = []
    @Published var tracks: [TrackName] = []
    @Published var assetsURL: URL?
    @Published var sessionURL: URL?
    @Published var sessionNote = ""
    @Published var status = "Drop a folder of .docx scripts here"
    @Published var busy = false
    @Published var targeted = false
    @Published var progress = 0.0
    @Published var canCancel = false
    @Published var step = 1
    @Published var assetsScanned = false
    @Published var assetsMissing = false
    @Published var copiedCount = 0
    // What is already in the session (read from Pro Tools when step 5 opens and again before
    // importing): grid slots that hold something, so new bases go in the free ones, not on top.
    @Published var takenSlots: Set<Int> = []
    @Published var sessionClips: [Int: [String]] = [:]  // slot -> clip names on the video track
    @Published var layoutNote = ""
    var tagTrackInUse = false  // the college tag track already has tags from earlier work
    @Published var assetsSource = ""  // where step 2's file list came from (shown under the folder path)
    private var assetFiles: [URL] = []
    private var assetsFromCatalog = false  // the list came from the Vault catalog, checked for the current scripts' codes
    private var cancelled = false

    static let stepNames = ["Scripts", "Find Assets", "Copy to Session", "Create Tracks", "Import Videos"]
    static let defaultAssetsPath = "/Volumes/omcprod/projects/Tools/Redslash/Nissan Retail/02_TM ASSETS_ New"

    init() {
        let path = UserDefaults.standard.string(forKey: "assetsPath") ?? Model.defaultAssetsPath
        assetsURL = URL(fileURLWithPath: path, isDirectory: true)
    }

    // MARK: steps

    // Is step n finished, so the next one can open?
    func ready(_ n: Int) -> Bool {
        switch n {
        case 1: return !scripts.isEmpty
        case 2: return assetsScanned && selectedCount > 0
        case 3: return sessionURL != nil && selectedCount > 0 && copiedCount >= neededFiles.count
        default: return true
        }
    }

    func reachable(_ n: Int) -> Bool {
        if n <= step { return true }
        for k in 1..<n where !ready(k) { return false }
        return true
    }

    func go(to n: Int) {
        if sessionURL != nil { refreshCopied() }
        guard !busy, n >= 1, n <= 5, reachable(n) else { return }
        step = n
        progress = 0
        if n == 2 && !assetsScanned { scanAssets() }
        if n == 3 { refreshCopied() }
        if n == 5 { previewPlan() }
    }

    // MARK: loading scripts

    func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for p in providers {
            group.enter()
            p.loadItem(forTypeIdentifier: "public.file-url", options: nil) { item, _ in
                if let data = item as? Data, let u = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock(); urls.append(u); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { self.loadScripts(urls: urls) }
        return true
    }

    func chooseScripts() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK { loadScripts(urls: panel.urls) }
    }

    func loadScripts(urls: [URL]) {
        status = "Reading scripts..."
        DispatchQueue.global(qos: .userInitiated).async {
            let docs = Parser.collectDocx(urls)
            let parsed = docs.map { Parser.parse($0) }
            DispatchQueue.main.async {
                self.scripts = parsed
                self.tracks = parsed.compactMap { (s: ScriptInfo) -> TrackName? in
                    let n = Model.trackName(for: s)
                    return n.isEmpty ? nil : TrackName(name: n)
                }
                // A list from the Vault catalog was checked for the old scripts' codes only: look again.
                if self.assetsFromCatalog {
                    self.assetsScanned = false
                    self.assetsFromCatalog = false
                }
                self.rebuild()
                if self.step == 2 && !self.assetsScanned { self.scanAssets() }
            }
        }
    }

    // One track per script, named with the ISCI from the script's header.
    // Falls back to the text before the first "_" in the file name (the PT Track Importer rule).
    static func trackName(for s: ScriptInfo) -> String {
        if !s.isci.isEmpty { return s.isci }
        let base = s.url.deletingPathExtension().lastPathComponent
        return (base.components(separatedBy: "_").first ?? base).trimmingCharacters(in: .whitespaces)
    }

    var pendingTracks: Int {
        tracks.filter { !$0.created && !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }.count
    }

    func clear() {
        scripts = []; items = []; tracks = []; progress = 0; step = 1; copiedCount = 0
        status = "Drop a folder of .docx scripts here"
    }

    // MARK: folders

    func chooseAssets() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose Assets Folder"
        guard panel.runModal() == .OK, let u = panel.url else { return }
        UserDefaults.standard.set(u.path, forKey: "assetsPath")
        assetsURL = u
        scanAssets()
    }

    func useDefaultAssets() {
        UserDefaults.standard.removeObject(forKey: "assetsPath")
        assetsURL = URL(fileURLWithPath: Model.defaultAssetsPath, isDirectory: true)
        scanAssets()
    }

    // The list of video files in the assets folder, then match every base against it.
    // The list comes from the Vault Browser's shared catalog when it can (about a second, read-only):
    // its folders that hold the scripts' codes are re-listed live, and if any base or college tag code
    // isn't in it, the whole folder is walked as before. `live` (Scan Again) always walks the folder.
    func scanAssets(live: Bool = false) {
        guard let u = assetsURL, !busy else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue else {
            assetsMissing = true
            assetsScanned = false
            assetsFromCatalog = false
            assetsSource = ""
            assetFiles = []
            rebuild()
            status = "Assets folder not found. Is the omcprod volume connected?"
            return
        }
        assetsMissing = false
        let useCatalog = !live && (UserDefaults.standard.object(forKey: "useVaultCatalog") as? Bool ?? true)
        status = useCatalog ? "Reading the Vault catalog (read-only)..." : "Scanning assets folder (read-only)..."
        busy = true
        let codes = scanCodes()
        DispatchQueue.global(qos: .userInitiated).async {
            var files: [URL] = []
            var source = ""
            var fromCatalog = false
            if useCatalog {
                let found = self.catalogFiles(root: u, codes: codes.bases + codes.tags)
                if let list = found.files {
                    let missing = Model.codesMissing(bases: codes.bases, tags: codes.tags, in: list)
                    if missing.isEmpty {
                        files = list
                        fromCatalog = true
                        source = found.note
                    } else {
                        let few = missing.prefix(3).joined(separator: ", ") + (missing.count > 3 ? " and \(missing.count - 3) more" : "")
                        source = "The Vault catalog doesn't have \(few), so the whole folder was scanned"
                    }
                } else {
                    source = "Vault catalog not used (\(found.note)), so the whole folder was scanned"
                }
            }
            if !fromCatalog {
                if useCatalog { DispatchQueue.main.async { self.status = "Scanning assets folder (read-only)..." } }
                let started = Date()
                files = Finder.scan(root: u)
                let secs = max(1, Int(Date().timeIntervalSince(started).rounded()))
                source = (source.isEmpty ? "Scanned the whole folder" : source) + " (\(secs) s)."
            }
            let list = files, note = source, catalogUsed = fromCatalog
            DispatchQueue.main.async {
                self.assetFiles = list
                self.assetsFromCatalog = catalogUsed
                self.assetsSource = note
                self.assetsScanned = true
                self.busy = false
                // New scripts came in while the catalog was read: check their codes too.
                let now = self.scanCodes()
                if catalogUsed && (now.bases != codes.bases || now.tags != codes.tags) {
                    self.assetsScanned = false
                    self.assetsFromCatalog = false
                    self.scanAssets()
                    return
                }
                self.rebuild()
            }
        }
    }

    // The base and college tag codes the scripts ask for.
    private func scanCodes() -> (bases: [String], tags: [String]) {
        let bases = Set(scripts.map { $0.baseCode }.filter { !$0.isEmpty })
        let tags = Set(scripts.filter { $0.college }.map { $0.tagCode }.filter { !$0.isEmpty })
        return (bases.sorted(), tags.sorted())
    }

    // Codes with no file of their own in `files`, matched the way Finder does (the code anywhere in the
    // file name; tags only in the college tag folders). Any of these means the folder walk is needed.
    static func codesMissing(bases: [String], tags: [String], in files: [URL]) -> [String] {
        let names = files.map { $0.lastPathComponent.lowercased() }
        let tagNames = files.filter { Finder.isCollegeTagFile($0) }.map { $0.lastPathComponent.lowercased() }
        let b = bases.filter { c in !names.contains { $0.contains(c.lowercased()) } }
        let t = tags.filter { c in !tagNames.contains { $0.contains(c.lowercased()) } }
        return b + t
    }

    // Call on a background thread. The helper reads the Vault Browser's catalog (the team app keeps it at
    // <vault>/_VaultApp/catalog/catalog.db) read-only and writes the assets folder's video files to a
    // temporary file. Returns nil and the reason when the catalog can't be used.
    private func catalogFiles(root: URL, codes: [String]) -> (files: [URL]?, note: String) {
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("ntp-catalog-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: out) }
        guard let planURL = writePlan(["root": root.path, "codes": codes, "out": out.path]) else {
            return (nil, "could not write a temporary file")
        }
        defer { try? FileManager.default.removeItem(at: planURL) }
        var answer: [String: Any]? = nil
        var fatal = ""
        let problem = runHelper(["catalog", planURL.path], cancellable: false) { ev in
            let kind = ev["event"] as? String ?? ""
            if kind == "catalog" { answer = ev }
            if kind == "fatal" { fatal = ev["message"] as? String ?? "" }
        }
        if let problem = problem { return (nil, problem) }
        guard let r = answer else { return (nil, fatal.isEmpty ? "no answer from the helper" : fatal) }
        guard (r["ok"] as? Bool) == true else { return (nil, r["reason"] as? String ?? "unknown reason") }
        guard let data = try? Data(contentsOf: out),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let paths = obj["files"] as? [String] else {
            return (nil, "the helper's file list could not be read")
        }
        var bits: [String] = []
        if let t = r["scanned_at"] as? Double {
            let f = DateFormatter()
            f.dateFormat = "MMM d, h:mm a"
            bits.append("scanned " + f.string(from: Date(timeIntervalSince1970: t)))
        }
        if let by = r["by"] as? String, !by.isEmpty { bits.append("by " + by) }
        var note = "From the Vault catalog" + (bits.isEmpty ? "" : " (" + bits.joined(separator: " ") + ")")
        let n = r["folders"] as? Int ?? 0
        note += n == 1 ? ", 1 folder re-checked live" : ", \(n) folders re-checked live"
        if let secs = r["seconds"] as? Double { note += String(format: " (%.1f s)", secs) }
        note += ". Scan Again walks the whole folder."
        return (paths.map { URL(fileURLWithPath: $0) }, note)
    }

    func chooseSession() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose Session Folder"
        guard panel.runModal() == .OK, let u = panel.url else { return }
        sessionURL = u
        let ptx = ((try? FileManager.default.contentsOfDirectory(atPath: u.path)) ?? []).filter { $0.lowercased().hasSuffix(".ptx") && !$0.hasPrefix(".") }
        sessionNote = ptx.isEmpty ? "No .ptx in this folder - check it is the session folder" : ptx[0]
        refreshCopied()
    }

    // How many of the chosen videos are already in the session's Assets folder.
    func refreshCopied() {
        guard let session = sessionURL else { copiedCount = 0; return }
        let assets = SessionPaths.assetsDir(session)
        copiedCount = neededFiles.filter {
            let dest = assets.appendingPathComponent($0.lastPathComponent)
            return FileManager.default.fileExists(atPath: dest.path) && Copier.size(dest) == Copier.size($0)
        }.count
    }

    // MARK: building the list

    // The college tags the scripts on one base call for, once each, in script order.
    // A script that names only the school takes the code another script gives for that school.
    static func collegeTags(_ list: [ScriptInfo]) -> [(code: String, school: String, length: String)] {
        var codes: [String: String] = [:]
        for s in list where s.college && !s.tagCode.isEmpty && !s.tagSchool.isEmpty { codes[s.tagSchool + "|" + s.length] = s.tagCode }
        var out: [(code: String, school: String, length: String)] = []
        var seen = Set<String>()
        let named = list.contains { $0.college && !($0.tagCode.isEmpty && $0.tagSchool.isEmpty) }
        for s in list where s.college {
            if named && s.tagCode.isEmpty && s.tagSchool.isEmpty { continue }
            let code = s.tagCode.isEmpty ? (codes[s.tagSchool + "|" + s.length] ?? "") : s.tagCode
            let key = code.isEmpty ? "school:" + s.tagSchool : code
            if seen.contains(key) { continue }
            seen.insert(key)
            out.append((code, s.tagSchool, s.length))
        }
        return out
    }

    func rebuild() {
        // The college tag files, found once.
        let tagPool = assetFiles.filter { Finder.isCollegeTagFile($0) }
        var groups: [String: [ScriptInfo]] = [:]
        for s in scripts where !s.baseCode.isEmpty { groups[s.baseCode, default: []].append(s) }
        var out: [BaseItem] = []
        for (_, list) in groups {
            let code = list[0].baseCode
            var counts: [String: Int] = [:]
            for s in list where !s.spot.isEmpty { counts[s.spot, default: 0] += 1 }
            let spot = counts.max { a, b in a.value != b.value ? a.value < b.value : a.key.count > b.key.count }?.key ?? ""
            let lengths = Array(Set(list.map { $0.length }.filter { !$0.isEmpty })).sorted()
            let length = lengths.first ?? ""
            let model = Finder.model(from: spot, title: list.first?.title ?? "")
            var status = BaseStatus.pending
            var cands: [Candidate] = []
            if assetsScanned { (status, cands) = Finder.candidates(code: code, spot: spot, length: length, in: assetFiles) }
            let label = [spot, length].filter { !$0.isEmpty }.joined(separator: " ") + " - " + code
            let marker = Model.markerTitle(model: model, spot: spot, length: length, code: code)
            var item = BaseItem(code: code, spot: spot, lengths: lengths, scriptCount: list.count, model: model,
                                status: status, candidates: cands, chosen: cands.first?.url,
                                include: status == .found, label: label, markerName: marker)
            for t in Model.collegeTags(list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) {
                var tag = CollegeTag(code: t.code, school: t.school.capitalized)
                if assetsScanned {
                    (tag.status, tag.candidates) = Finder.tagCandidates(code: t.code, school: t.school,
                                                                        length: t.length.isEmpty ? length : t.length, in: tagPool)
                    tag.chosen = tag.candidates.first?.url
                }
                if tag.school.isEmpty, let f = tag.chosen { tag.school = Finder.schoolName(fromTag: f) }
                item.tags.append(tag)
            }
            if item.college {
                let names = item.tags.map { $0.name }
                item.label += " + " + (names.count == 1 ? "\(names[0]) tag" : "\(names.count) college tags")
                item.markerName += " - " + names.joined(separator: " / ")
                item.include = status == .found && item.tags.allSatisfy { $0.status == .found }
            }
            out.append(item)
        }
        out.sort { a, b in
            if a.model != b.model {
                if a.model == "Other" { return false }
                if b.model == "Other" { return true }
                return a.model < b.model
            }
            if a.spot != b.spot { return a.spot < b.spot }
            let al = Int(a.lengths.first?.dropFirst() ?? "0") ?? 0, bl = Int(b.lengths.first?.dropFirst() ?? "0") ?? 0
            if al != bl { return al > bl }
            return a.code < b.code
        }
        items = out
        let need = out.filter {
            $0.status == .multiple || $0.status == .guess || $0.status == .missing || $0.tags.contains { $0.status != .found }
        }.count
        let found = out.filter { $0.status == .found }.count
        status = scripts.isEmpty ? "Drop a folder of .docx scripts here"
            : !assetsScanned ? "\(scripts.count) scripts need \(out.count) base videos."
            : "\(scripts.count) scripts -> \(out.count) base videos · \(found) found" + (need > 0 ? " · \(need) need you" : "")
    }

    // Marker name: car name, then the spot's title and length. "Rogue - Comfortable :30".
    // The car name is taken off the front of the title so it is not said twice.
    static func markerTitle(model: String, spot: String, length: String, code: String) -> String {
        var title = spot.trimmingCharacters(in: .whitespaces)
        let car = ["Other", "Multi-Model", "Heisman", ""].contains(model) ? "" : model
        if !car.isEmpty && title.lowercased().hasPrefix(car.lowercased()) {
            let rest = String(title.dropFirst(car.count))
            if rest.isEmpty || !(rest.first!.isLetter || rest.first!.isNumber) {
                title = rest.trimmingCharacters(in: CharacterSet(charactersIn: " -:_"))
            }
        }
        if title.lowercased() == car.lowercased() { title = "" }
        var parts = [car, title].filter { !$0.isEmpty }
        if parts.isEmpty { parts = [code] }
        return parts.joined(separator: " - ") + (length.isEmpty ? "" : " " + length)
    }

    func isFirstInSection(_ id: UUID) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        return i == 0 || items[i - 1].model != items[i].model
    }

    // Half-hour grid for included bases, in list order.
    static var startHour: Int { UserDefaults.standard.object(forKey: "startHour") as? Int ?? 1 }
    static var stepMinutes: Int { UserDefaults.standard.object(forKey: "stepMinutes") as? Int ?? 30 }
    var useOpenSpace: Bool { UserDefaults.standard.object(forKey: "findOpenSpace") as? Bool ?? true }

    // Grid slot n: 01:00:00:00, 01:30:00:00, 02:00:00:00...
    static func gridTC(_ slot: Int) -> String {
        let total = startHour * 60 + slot * stepMinutes
        return String(format: "%02d:%02d:00:00", total / 60, total % 60)
    }

    // Which slot a grid time is, if it is one.
    static func slotOf(_ tc: String) -> Int? {
        let parts = tc.split(separator: ":").compactMap { Int($0.prefix(2)) }
        guard parts.count == 4, parts[2] == 0, parts[3] == 0 else { return nil }
        let minutes = parts[0] * 60 + parts[1] - startHour * 60
        guard minutes >= 0, minutes % stepMinutes == 0 else { return nil }
        return minutes / stepMinutes
    }

    // Where a base's picture starts. Bases already imported keep their time; the rest take the free
    // slots in list order, skipping slots that already hold something in the session.
    func timecode(for id: UUID) -> String {
        let inc = items.filter { $0.include && $0.chosen != nil }
        if let it = inc.first(where: { $0.id == id }), it.imported, !it.markTC.isEmpty { return it.markTC }
        var used: Set<Int> = useOpenSpace ? takenSlots : []
        for it in inc where it.imported && !it.markTC.isEmpty {
            if let k = Model.slotOf(it.markTC) { used.insert(k) }
        }
        var slot = 0
        for it in inc where !(it.imported && !it.markTC.isEmpty) {
            while used.contains(slot) { slot += 1 }
            if it.id == id { return Model.gridTC(slot) }
            slot += 1
        }
        return ""
    }

    // "This base is already in the session at 01:30:00:00": the time of a slot whose video clip has
    // this base's file name.
    func alreadyIn(_ it: BaseItem) -> String {
        guard !it.imported, let file = it.chosen else { return "" }
        let stem = file.deletingPathExtension().lastPathComponent.lowercased()
        for k in sessionClips.keys.sorted() {
            if (sessionClips[k] ?? []).contains(where: { $0.lowercased().hasPrefix(stem) }) { return Model.gridTC(k) }
        }
        return ""
    }

    var selectedCount: Int { items.filter { $0.include && $0.chosen != nil }.count }

    // Every file step 3 copies: each chosen base and its college tag, once each.
    var neededFiles: [URL] {
        var seen = Set<String>()
        var out: [URL] = []
        for it in items where it.include && it.chosen != nil {
            for maybe in [it.chosen] + it.tags.map({ $0.chosen }) {
                guard let u = maybe else { continue }
                if !seen.contains(u.path) {
                    seen.insert(u.path)
                    out.append(u)
                }
            }
        }
        return out
    }

    func planText() -> String {
        var lines: [String] = []
        for it in items where it.include && it.chosen != nil {
            var line = "\(timecode(for: it.id))\t\(it.markerName)\t\(it.chosen!.path)"
            for t in it.tags { if let u = t.chosen { line += "\t" + u.path } }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    func copyPlan() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(planText(), forType: .string)
        status = "Plan copied (timecode, marker name, source path)"
    }

    // MARK: copy

    func cancel() { cancelled = true }

    private func setCopyState(_ id: UUID, tag: UUID?, _ text: String, _ ok: Bool) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if let t = tag, let j = items[i].tags.firstIndex(where: { $0.id == t }) {
            items[i].tags[j].copyState = text
            items[i].tags[j].copyOK = ok
        } else if tag == nil {
            items[i].copyState = text
            items[i].copyOK = ok
        }
    }

    func startCopy() {
        guard let session = sessionURL else { return }
        // Each file once; several spots can share a base or a tag.
        var order: [URL] = []
        var targets: [String: [(id: UUID, tag: UUID?)]] = [:]
        for it in items where it.include && it.chosen != nil {
            var files: [(URL, UUID?)] = [(it.chosen!, nil)]
            for t in it.tags { if let u = t.chosen { files.append((u, t.id)) } }
            for (u, tagID) in files {
                if targets[u.path] == nil { order.append(u) }
                targets[u.path, default: []].append((it.id, tagID))
            }
        }
        let work = order
        let owners = targets
        guard !work.isEmpty else { return }
        busy = true; canCancel = true; cancelled = false; progress = 0
        DispatchQueue.global(qos: .userInitiated).async {
            var done = 0
            for src in work {
                if self.cancelled { break }
                let n = done + 1
                let who = owners[src.path] ?? []
                DispatchQueue.main.async {
                    self.status = "Copying \(n) of \(work.count): \(src.lastPathComponent)"
                    for o in who { self.setCopyState(o.id, tag: o.tag, "Copying...", true) }
                }
                let (ok, msg) = Copier.copy(src: src, sessionDir: session)
                done += 1
                let fraction = Double(done) / Double(work.count)
                DispatchQueue.main.async {
                    for o in who { self.setCopyState(o.id, tag: o.tag, msg, ok) }
                    self.progress = fraction
                }
            }
            DispatchQueue.main.async {
                let bad = self.items.filter { !$0.copyOK || $0.tags.contains { !$0.copyOK } }.count
                self.status = self.cancelled ? "Cancelled after \(done) of \(work.count)"
                    : "Done: \(done) processed" + (bad > 0 ? " · \(bad) need attention" : "") + ". Originals were not touched."
                self.busy = false
                self.canCancel = false
                self.refreshCopied()
            }
        }
    }

    // MARK: Pro Tools

    // A reason to stop if Pro Tools has a different session open than the folder chosen here.
    // nil when they match, or when there is nothing to compare (no folder chosen, no Edit window, no .ptx).
    private func sessionMismatch() -> String? {
        guard let session = sessionURL, let edit = PT.editWindow() else { return nil }
        let openName = PT.str(edit, "AXTitle").dropFirst("Edit:".count).trimmingCharacters(in: .whitespaces)
        let ptx = ((try? FileManager.default.contentsOfDirectory(atPath: session.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".ptx") && !$0.hasPrefix(".") }
            .map { ($0 as NSString).deletingPathExtension }
        if !ptx.isEmpty && !ptx.contains(openName) {
            return "Pro Tools has \"\(openName)\" open, but the session folder you chose holds \(ptx.joined(separator: ", ")). Nothing was changed."
        }
        return nil
    }

    // One blank track per script, named with its ISCI. Same keystrokes as PT Track Importer:
    // Cmd+Shift+N, Tab, the name, Return. New tracks go below the track selected in Pro Tools.
    func startTracks() {
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(prompt) else {
            status = "Allow this app in Settings > Privacy & Security > Accessibility, then try again"
            return
        }
        var work: [(id: UUID, name: String)] = []
        for t in tracks where !t.created {
            let n = t.name.trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { work.append((t.id, n)) }
        }
        if work.isEmpty {
            if !tracks.isEmpty { status = "All tracks are already created. Clear and reload the scripts to start over." }
            return
        }
        guard PT.running() != nil else { status = "Open your session in Pro Tools first"; return }
        if let problem = sessionMismatch() { status = problem; return }

        let d = UserDefaults.standard.object(forKey: "keyDelay") as? Double ?? 0.3
        busy = true; canCancel = true; cancelled = false; progress = 0
        DispatchQueue.global(qos: .userInitiated).async {
            PT.activate()
            Thread.sleep(forTimeInterval: 1.0)

            var done = 0
            var lostFocus = false
            for w in work {
                if self.cancelled { break }
                if !PT.isFront() { lostFocus = true; break }
                let n = done + 1
                DispatchQueue.main.async { self.status = "Creating track \(n) of \(work.count): \(w.name)" }

                PT.key(45, flags: [.maskCommand, .maskShift]) // Cmd+Shift+N
                Thread.sleep(forTimeInterval: d)
                PT.key(48)                                    // Tab
                Thread.sleep(forTimeInterval: d)
                PT.typeText(w.name)
                Thread.sleep(forTimeInterval: d)
                PT.key(36)                                    // Return
                Thread.sleep(forTimeInterval: d * 3)

                done += 1
                let p = Double(done) / Double(work.count)
                DispatchQueue.main.async {
                    if let i = self.tracks.firstIndex(where: { $0.id == w.id }) { self.tracks[i].created = true }
                    self.progress = p
                }
            }
            let finished = done
            let lost = lostFocus
            DispatchQueue.main.async {
                if lost { self.status = "Stopped: Pro Tools lost focus after \(finished) of \(work.count) tracks" }
                else if self.cancelled { self.status = "Cancelled after \(finished) of \(work.count) tracks" }
                else { self.status = "Done: \(finished) track\(finished == 1 ? "" : "s") created" }
                self.busy = false
                self.canCancel = false
            }
        }
    }

    // MARK: import into Pro Tools

    private func setState(_ id: UUID, _ text: String, _ ok: Bool) {
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].importState = text; items[i].importOK = ok }
    }

    // The copy of a base inside the session's Assets folder: the only file Pro Tools is ever given.
    private func sessionCopy(_ it: BaseItem) -> URL? {
        guard let session = sessionURL, let src = it.chosen else { return nil }
        return SessionPaths.assetsDir(session).appendingPathComponent(src.lastPathComponent)
    }

    // A college tag's copy in the session's Assets folder.
    private func tagCopy(_ t: CollegeTag) -> URL? {
        guard let session = sessionURL, let src = t.chosen else { return nil }
        return SessionPaths.assetsDir(session).appendingPathComponent(src.lastPathComponent)
    }

    // The spot's length in seconds, from the script: ":30" -> 30.
    static func seconds(_ it: BaseItem) -> Int { Int(it.lengths.first?.dropFirst() ?? "0") ?? 0 }

    // What the row says once things have happened to a base.
    static func describe(_ it: BaseItem) -> String {
        var parts: [String] = []
        if it.imported { parts.append("Video in at \(it.startTC)") }
        if it.audioDone { parts.append("audio on \(Model.audioTrackName)") }
        if it.trimDone { parts.append("trimmed to the 2-pop") }
        let placed = it.tags.filter { $0.done }
        if placed.count == 1 { parts.append("\(placed[0].name) tag at \(placed[0].tc)") }
        if placed.count > 1 { parts.append("\(placed.count) college tags on playlists") }
        if it.markerDone { parts.append("marker at \(it.markTC)") }
        var text = parts.joined(separator: " · ")
        if !it.failNote.isEmpty {
            if !text.isEmpty { text += ". " }
            text += it.failNote
        }
        return text
    }

    private func store(_ p: Placement, for id: UUID, key: String) {
        guard let i = items.firstIndex(where: { $0.id == id }), !items[i].imported else { return }
        items[i].planKey = key
        items[i].planOK = p.ok
        items[i].markTC = p.mark
        items[i].startTC = p.start
        items[i].trimTC = p.trim
        items[i].planNote = p.note
        for j in items[i].tags.indices {
            let key = items[i].tags[j].id.uuidString
            items[i].tags[j].tc = p.tagTCs[key] ?? ""
            items[i].tags[j].endTC = p.tagEnds[key] ?? ""
            items[i].tags[j].note = p.tagNotes[key] ?? ""
        }
    }

    private func makeJob(for it: BaseItem, file: URL) -> Job {
        var tags: [(id: UUID, file: URL)] = []
        for t in it.tags {
            if let u = tagCopy(t), FileManager.default.fileExists(atPath: u.path) { tags.append((t.id, u)) }
        }
        return Job(id: it.id, file: file, mark: timecode(for: it.id), tags: tags, spotSeconds: Model.seconds(it))
    }

    // Call on a background thread. Asks Pro Tools what is already on the timeline. Returns nil when
    // that worked, else why not (what was known before is kept).
    private func readLayout() -> String? {
        let plan: [String: Any] = ["first": Model.gridTC(0), "step_minutes": Model.stepMinutes,
                                   "audio_tracks": [Model.audioTrackName, Model.tagAudioTrackName],
                                   "tag_track": Model.tagAudioTrackName]
        guard let url = writePlan(plan) else { return "Could not write the plan for the scripting helper" }
        defer { try? FileManager.default.removeItem(at: url) }
        var layout: [String: Any]? = nil
        var fatal: String? = nil
        let problem = runHelper(["layout", url.path]) { obj in
            let event = obj["event"] as? String ?? ""
            if event == "layout" { layout = obj }
            if event == "fatal" { fatal = obj["message"] as? String ?? "The helper stopped" }
        }
        if let p = problem { return p }
        if let f = fatal { return f }
        guard let got = layout else { return "The scripting helper stopped early (see the log)" }
        let taken = Set(got["taken"] as? [Int] ?? [])
        var clips: [Int: [String]] = [:]
        for (key, value) in got["clips"] as? [String: Any] ?? [:] {
            if let k = Int(key), let names = value as? [String] { clips[k] = names }
        }
        let tagUsed = got["tag_track_used"] as? Bool ?? false
        let fromMarkers = (got["how"] as? String) == "markers"
        var note = ""
        if !taken.isEmpty {
            let times = taken.sorted().prefix(8).map { String(Model.gridTC($0).prefix(5)) }
            note = "Already in the session: " + times.joined(separator: ", ") + (taken.count > 8 ? "..." : "")
            note += fromMarkers ? " (from its markers)." : "."
            note += " New bases go in the open slots."
        }
        PT.onMain {
            self.takenSlots = taken
            self.sessionClips = clips
            self.tagTrackInUse = tagUsed
            self.layoutNote = note
        }
        return nil
    }

    // Bases whose 2-pop hasn't been read for their current file and time.
    private func pendingJobs() -> [Job] {
        var jobs: [Job] = []
        for it in items where it.include && it.chosen != nil && !it.imported {
            guard let file = sessionCopy(it), FileManager.default.fileExists(atPath: file.path) else { continue }
            let job = makeJob(for: it, file: file)
            if it.planKey != job.key || !it.planOK { jobs.append(job) }
        }
        return jobs
    }

    private func planSummary() -> String {
        let all = items.filter { $0.include && $0.chosen != nil && !$0.imported }
        let noPop = all.filter { $0.planOK && $0.trimTC.isEmpty }.count
        let early = all.filter { !$0.planOK }.count
        let tags = all.reduce(0) { $0 + $1.tags.filter { !$0.tc.isEmpty }.count }
        var text = "Picture starts on each time shown, with the 2-pop two seconds before it."
        if tags > 0 { text += " College tags: \(tags), each under its base at the end of the spot." }
        if noPop > 0 { text += " \(noPop) with no 2-pop will not be trimmed." }
        if early > 0 { text += " \(early) would start before the session start." }
        return text
    }

    // Opening step 5 reads the head of each base, so the list shows where every clip will go
    // before anything is sent to Pro Tools. Bases already read for the same file and time are skipped.
    // With "Use open space" on, it first asks Pro Tools what is already in the session.
    func previewPlan() {
        guard !busy, sessionURL != nil else { return }
        guard items.contains(where: { $0.include && $0.chosen != nil && !$0.imported }) else { return }
        let openSpace = useOpenSpace
        busy = true; cancelled = false
        status = openSpace ? "Checking what's already in the session..." : "Reading the base videos..."
        DispatchQueue.global(qos: .userInitiated).async {
            let layoutProblem = openSpace ? self.readLayout() : nil
            var jobs: [Job] = []
            PT.onMain { jobs = self.pendingJobs() }
            if !jobs.isEmpty {
                let n = jobs.count
                DispatchQueue.main.async { self.status = "Finding the 2-pop in \(n) base video\(n == 1 ? "" : "s")..." }
            }
            let result = self.makePlan(jobs)
            DispatchQueue.main.async {
                for j in jobs { if let p = result.plans[j.id] { self.store(p, for: j.id, key: j.key) } }
                self.busy = false
                var text = result.problem ?? self.planSummary()
                if let lp = layoutProblem {
                    text += " Couldn't check what's already in the session (\(lp)); that is checked again when you import."
                }
                self.status = text
            }
        }
    }

    // Step 5. Each video goes in with the keystrokes checked on Pro Tools, placed so that its first
    // frame of picture is on the half-hour mark. Then, through Pro Tools' scripting service:
    // audio onto one stereo track, the slate trimmed off up to the 2-pop, and a marker at picture start.
    // Audio depends on the setting:
    //   "one"  - every base's audio on ONE stereo track (BASE VIDEO AUDIO)
    //   "each" - Pro Tools' own behaviour: a new audio track per video
    //   "none" - video only
    func startImport() {
        guard let session = sessionURL else { return }
        let prompt = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        guard AXIsProcessTrustedWithOptions(prompt) else {
            status = "Allow this app in Settings > Privacy & Security > Accessibility, then try again"
            return
        }
        let mode = UserDefaults.standard.string(forKey: "audioMode") ?? "one"
        let trimOn = UserDefaults.standard.object(forKey: "trimToPop") as? Bool ?? true
        let markersOn = UserDefaults.standard.object(forKey: "addMarkers") as? Bool ?? true

        var work: [Job] = []   // video still to import
        var owed: [UUID] = []  // video already in, something else still to do
        var files: [URL] = []
        for it in items where it.include && it.chosen != nil {
            guard let file = sessionCopy(it) else { continue }
            let tagFiles = it.tags.compactMap { tagCopy($0) }
            if !it.imported {
                work.append(makeJob(for: it, file: file))
                files += tagFiles
            } else if Model.owes(it, mode: mode, trimOn: trimOn, markersOn: markersOn) {
                owed.append(it.id)
                files.append(file)
                files += tagFiles
            }
        }
        if UserDefaults.standard.bool(forKey: "firstOnly") { work = Array(work.prefix(1)) }
        if work.isEmpty && owed.isEmpty {
            if selectedCount > 0 { status = "Everything checked is already done. Clear and reload the scripts to start over." }
            return
        }
        let paths: [URL] = work.map { $0.file } + files
        let missing = paths.filter { !FileManager.default.fileExists(atPath: $0.path) }
        if !missing.isEmpty {
            status = "\(missing.count) of these are not in the session's Assets folder yet. Copy them first (step 3)."
            return
        }

        // Never import into the wrong session.
        guard PT.running() != nil else { status = "Open your session in Pro Tools first"; return }
        if !work.isEmpty {
            guard PT.editWindow() != nil else { status = "Open the session's Edit window in Pro Tools first"; return }
        }
        if let problem = sessionMismatch() { status = problem; return }

        let withAudio = (mode == "each")
        let d = UserDefaults.standard.object(forKey: "keyDelay") as? Double ?? 0.3
        let openSpace = useOpenSpace
        let workIDs = work.map { $0.id }
        busy = true; canCancel = true; cancelled = false; progress = 0
        if !work.isEmpty { status = openSpace ? "Checking what's already in the session..." : "Finding the 2-pop in each base video..." }
        DispatchQueue.global(qos: .userInitiated).async {
            var done = 0
            var skipped = 0
            var failure: String? = nil
            var finishIDs = owed

            if !workIDs.isEmpty && openSpace {
                // Never on top of what's already there: read the session first, so the times below
                // skip the slots that hold something.
                if let problem = self.readLayout() {
                    DispatchQueue.main.async {
                        self.status = "Nothing was imported: couldn't check what's already in the session (\(problem)). "
                            + "To import on the grid anyway, turn off \"Use open space\" in Settings."
                        self.busy = false
                        self.canCancel = false
                    }
                    return
                }
                DispatchQueue.main.async { self.status = "Finding the 2-pop in each base video..." }
            }
            var work: [Job] = []
            PT.onMain {
                for id in workIDs {
                    if let it = self.items.first(where: { $0.id == id }), let file = self.sessionCopy(it) {
                        work.append(self.makeJob(for: it, file: file))
                    }
                }
            }

            if !work.isEmpty {
                // Read the files again now that Pro Tools is open, so the session's frame rate and
                // start time are taken into account. Nothing is imported if this cannot be done.
                let needSession = mode == "one" || trimOn || markersOn
                let result = self.makePlan(work, needSession: needSession)
                if let problem = result.problem {
                    let stopped = self.cancelled
                    DispatchQueue.main.async {
                        self.status = stopped ? "Cancelled. Nothing was imported." : "Nothing was imported. " + problem
                        self.busy = false
                        self.canCancel = false
                    }
                    return
                }
                PT.onMain { for j in work { if let p = result.plans[j.id] { self.store(p, for: j.id, key: j.key) } } }

                PT.activate()
                _ = PT.wait(3, until: { PT.isFront() })
                Thread.sleep(forTimeInterval: 0.8)
                for w in work {
                    if self.cancelled { break }
                    guard let p = result.plans[w.id] else { continue }
                    if !p.ok {
                        skipped += 1
                        let skipText = "Skipped: " + p.note + ". Set an earlier session start in Pro Tools (Setup > Session) or a later first hour in Settings."
                        let fraction = Double(done + skipped) / Double(work.count)
                        DispatchQueue.main.async {
                            self.setState(w.id, skipText, false)
                            self.progress = fraction
                        }
                        continue
                    }
                    let n = done + skipped + 1
                    DispatchQueue.main.async {
                        self.status = "Importing video \(n) of \(work.count), picture at \(w.mark): \(w.file.lastPathComponent)"
                        self.setState(w.id, "Importing video...", true)
                    }
                    do {
                        try PT.importVideo(file: w.file, tc: p.start, withAudio: withAudio, delay: d, cancelled: { self.cancelled })
                        done += 1
                        finishIDs.append(w.id)
                        let fraction = Double(done + skipped) / Double(work.count)
                        DispatchQueue.main.async {
                            if let i = self.items.firstIndex(where: { $0.id == w.id }) {
                                self.items[i].imported = true
                                self.items[i].importOK = true
                                self.items[i].importState = Model.describe(self.items[i])
                            }
                            self.progress = fraction
                        }
                    } catch {
                        let reason = error.localizedDescription
                        failure = reason
                        DispatchQueue.main.async { self.setState(w.id, "Stopped: \(reason)", false) }
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.3 + d * 2)
                }
            }

            // Audio, trims and markers, only if the video part went cleanly.
            var note = ""
            if failure == nil && !self.cancelled && !finishIDs.isEmpty {
                let r = self.finish(session: session, ids: finishIDs, mode: mode, trimOn: trimOn, markersOn: markersOn)
                if let fatal = r.fatal {
                    note = " Audio, trims and markers were not finished: \(fatal)"
                } else {
                    var did: [String] = []
                    if r.audio > 0 { did.append("Audio for \(r.audio) on \(Model.audioTrackName)") }
                    if r.trims > 0 { did.append("\(r.trims) trimmed to the 2-pop") }
                    if r.markers > 0 { did.append("\(r.markers) marker\(r.markers == 1 ? "" : "s") added") }
                    if !did.isEmpty { note = " " + did.joined(separator: " · ") + "." }
                    if r.failed > 0 { note += " \(r.failed) step\(r.failed == 1 ? "" : "s") failed (see the rows in red)." }
                }
                // College tag audio, under each base; a second school on one base goes on a playlist.
                if mode != "none" && !self.cancelled {
                    let t = self.placeTags(session: session, ids: finishIDs, delay: d)
                    if t.placed > 0 {
                        var line = " \(t.placed) college tag\(t.placed == 1 ? "" : "s") on \(Model.tagAudioTrackName)"
                        if t.playlists > 0 { line += " (\(t.playlists) extra playlist\(t.playlists == 1 ? "" : "s"))" }
                        note += line + "."
                    }
                    if t.failed > 0 { note += " \(t.failed) college tag\(t.failed == 1 ? "" : "s") not placed (see the rows in red)." }
                    if let fatal = t.fatal { note += " College tags: \(fatal)" }
                }
            }
            if skipped > 0 { note += " \(skipped) skipped (see the rows in red)." }

            let finished = done
            let why = failure
            let total = work.count
            let tail = note
            DispatchQueue.main.async {
                if let f = why { self.status = "Stopped after \(finished) of \(total) videos: \(f)" }
                else if self.cancelled { self.status = "Cancelled after \(finished) of \(total) videos" }
                else if total == 0 { self.status = "Videos were already in." + tail }
                else { self.status = "Done: \(finished) base video\(finished == 1 ? "" : "s") imported." + tail }
                self.busy = false
                self.canCancel = false
            }
        }
    }

    // MARK: Pro Tools scripting (placement, audio on one track, trims, markers)

    static let audioTrackName = "BASE VIDEO AUDIO"
    static let tagAudioTrackName = "Base College Tag Audio"

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/NissanTaggingPrep/scripting.log")
    }

    func revealLog() {
        let url = Model.logURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            status = "No scripting log yet. It is written the first time step 5 runs."
        }
    }

    // python3 comes with Apple's Command Line Tools (or Xcode). On a Mac without them, /usr/bin/python3
    // is only a stub that pops up an installer, so check the tools are really there before using it.
    static func pythonPath() -> String? {
        let fm = FileManager.default
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        p.arguments = ["-p"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        if (try? p.run()) != nil {
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            let dir = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if p.terminationStatus == 0 && !dir.isEmpty && fm.isExecutableFile(atPath: dir + "/usr/bin/python3") {
                return "/usr/bin/python3"
            }
        }
        let others = ["/Library/Developer/CommandLineTools/usr/bin/python3",
                      "/opt/homebrew/bin/python3",
                      "/usr/local/bin/python3"]
        return others.first { fm.isExecutableFile(atPath: $0) }
    }

    // Runs the bundled helper, which talks to Pro Tools' scripting service on this Mac only,
    // and hands each JSON line it prints to `onEvent`. Returns a reason if it could not run.
    private func runHelper(_ args: [String], cancellable: Bool = true, onEvent: ([String: Any]) -> Void) -> String? {
        guard let helper = Bundle.main.url(forResource: "ptsl_helper", withExtension: "py") else {
            return "The scripting helper is missing from the app. Rebuild it with build.sh."
        }
        guard let python = Model.pythonPath() else {
            return "This step needs Apple's Command Line Tools. In Terminal run: xcode-select --install, then try again."
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-u", helper.path] + args
        var env = ProcessInfo.processInfo.environment
        env["BVF_LOG"] = Model.logURL.path
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return "Could not start the scripting helper: \(error.localizedDescription)" }

        let handle = out.fileHandleForReading
        var buffer = Data()
        while true {
            if cancellable && cancelled && p.isRunning { p.terminate() }
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<nl])
                buffer = Data(buffer[buffer.index(after: nl)...])
                if let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] { onEvent(obj) }
            }
        }
        p.waitUntilExit()
        return nil
    }

    // One base and the time its first frame of picture should land on.
    struct Job {
        let id: UUID
        let file: URL
        let mark: String
        var tags: [(id: UUID, file: URL)] = []  // college tags' session copies
        var spotSeconds = 0
        var key: String { ([file.path, mark] + tags.map { $0.file.path }).joined(separator: "|") }
    }

    // Where a base goes, worked out from the file itself.
    struct Placement {
        var mark = ""
        var start = ""  // where the start of the file goes
        var trim = ""   // the 2-pop; empty when there is nothing to trim
        var ok = true   // false when the clip would start before the session start
        var note = ""
        var tagTCs: [String: String] = [:]   // college tag id -> where its start goes
        var tagEnds: [String: String] = [:]
        var tagNotes: [String: String] = [:]
    }

    // Is there anything left to do in Pro Tools for a base whose video is already in?
    static func owes(_ it: BaseItem, mode: String, trimOn: Bool, markersOn: Bool) -> Bool {
        let name = it.markerName.trimmingCharacters(in: .whitespaces)
        let tagLeft = mode != "none" && it.tags.contains { $0.chosen != nil && !$0.tc.isEmpty && !$0.done }
        return (mode == "one" && !it.audioDone)
            || (trimOn && !it.trimTC.isEmpty && !it.trimDone)
            || (markersOn && !name.isEmpty && !it.markerDone)
            || tagLeft
    }

    private func writePlan(_ plan: [String: Any]) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ntp-plan-\(UUID().uuidString).json")
        guard let data = try? JSONSerialization.data(withJSONObject: plan), (try? data.write(to: url)) != nil else { return nil }
        return url
    }

    // Call on a background thread. The helper reads the head of each file, finds the 2-pop, and says
    // where the clip must start so that picture lands on its mark. It asks Pro Tools for the session's
    // frame rate and start time when Pro Tools is open. Nothing in Pro Tools is changed.
    // With `needSession`, it is an error if Pro Tools did not answer.
    private func makePlan(_ jobs: [Job], needSession: Bool = false) -> (plans: [UUID: Placement], problem: String?) {
        if jobs.isEmpty { return ([:], nil) }
        var list: [[String: Any]] = []
        for j in jobs {
            var entry: [String: Any] = ["id": j.id.uuidString, "file": j.file.path, "mark": j.mark]
            if !j.tags.isEmpty {
                entry["tags"] = j.tags.map { ["tag_id": $0.id.uuidString, "file": $0.file.path] }
                entry["spot_seconds"] = j.spotSeconds
            }
            list.append(entry)
        }
        guard let planURL = writePlan(["items": list]) else {
            return ([:], "Could not write the plan for the scripting helper")
        }
        defer { try? FileManager.default.removeItem(at: planURL) }

        var plans: [UUID: Placement] = [:]
        var fatal: String? = nil
        var checked = false
        let problem = runHelper(["plan", planURL.path]) { obj in
            let event = obj["event"] as? String ?? ""
            if event == "fatal" {
                fatal = obj["message"] as? String ?? "The helper stopped"
            } else if event == "done" {
                checked = obj["session_checked"] as? Bool ?? false
            } else if event == "plan", let id = UUID(uuidString: obj["id"] as? String ?? "") {
                let mark = obj["mark"] as? String ?? ""
                var p = Placement()
                p.mark = mark
                p.start = obj["start_tc"] as? String ?? mark
                p.trim = obj["trim_tc"] as? String ?? ""
                p.ok = obj["ok"] as? Bool ?? true
                p.note = obj["note"] as? String ?? ""
                for t in obj["tags"] as? [[String: Any]] ?? [] {
                    let key = t["tag_id"] as? String ?? ""
                    p.tagTCs[key] = t["tag_tc"] as? String ?? ""
                    p.tagEnds[key] = t["tag_end_tc"] as? String ?? ""
                    p.tagNotes[key] = t["tag_note"] as? String ?? ""
                }
                plans[id] = p
            }
        }
        if let p = problem { return ([:], p) }
        if let f = fatal { return ([:], f) }
        if plans.count < jobs.count { return ([:], "The helper could not read every base video (see the log)") }
        if needSession && !checked {
            return ([:], "Pro Tools' scripting service did not answer, so the session's frame rate and start time could not be checked (see the log).")
        }
        return (plans, nil)
    }

    // Call on a background thread. For every base whose video is in: its audio onto the one stereo
    // track, the slate trimmed off up to the 2-pop, and a marker at picture start. Each part is left
    // out when it is switched off in Settings or already done, so a run can be resumed.
    private func finish(session: URL, ids: [UUID], mode: String, trimOn: Bool, markersOn: Bool)
        -> (audio: Int, trims: Int, markers: Int, failed: Int, fatal: String?) {
        let ptx = ((try? FileManager.default.contentsOfDirectory(atPath: session.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".ptx") && !$0.hasPrefix(".") }
            .map { ($0 as NSString).deletingPathExtension }

        var list: [[String: Any]] = []
        PT.onMain {
            for i in self.items.indices where ids.contains(self.items[i].id) {
                let it = self.items[i]
                guard let file = self.sessionCopy(it) else { continue }
                let name = it.markerName.trimmingCharacters(in: .whitespaces)
                let doAudio = mode == "one" && !it.audioDone
                let doTrim = trimOn && !it.trimTC.isEmpty && (!it.trimDone || doAudio)
                let doMarker = markersOn && !name.isEmpty && !it.markerDone
                let trimAudio = (mode == "one")
                let tagWork = mode != "none" && it.tags.contains { $0.chosen != nil && !$0.tc.isEmpty && !$0.done }
                if doAudio || doTrim || doMarker || tagWork { self.items[i].failNote = "" }
                if !doAudio && !doTrim && !doMarker { continue }
                let entry: [String: Any] = ["id": it.id.uuidString, "file": file.path,
                                            "start_tc": it.startTC, "trim_tc": it.trimTC, "mark": it.markTC,
                                            "marker_name": name, "do_audio": doAudio, "do_trim": doTrim,
                                            "trim_audio": trimAudio, "do_marker": doMarker]
                list.append(entry)
            }
        }
        if list.isEmpty { return (0, 0, 0, 0, nil) }

        let plan: [String: Any] = ["session_dir": session.path, "track": Model.audioTrackName,
                                   "marker_ruler": "SPOT", "expected_sessions": ptx, "items": list]
        guard let planURL = writePlan(plan) else {
            return (0, 0, 0, 0, "Could not write the plan for the scripting helper")
        }
        defer { try? FileManager.default.removeItem(at: planURL) }
        DispatchQueue.main.async { self.status = "Finishing in Pro Tools: audio, trims and markers..." }

        var audio = 0
        var trims = 0
        var markers = 0
        var failed = 0
        var fatal: String? = nil
        var sawDone = false
        let problem = runHelper(["finish", planURL.path]) { obj in
            let event = obj["event"] as? String ?? ""
            let message = obj["message"] as? String ?? ""
            if event == "status" {
                DispatchQueue.main.async { self.status = message }
            } else if event == "fatal" {
                fatal = message
            } else if event == "done" {
                sawDone = true
            } else if event == "item" {
                let ok = obj["ok"] as? Bool ?? false
                let stage = obj["stage"] as? String ?? ""
                if !ok { failed += 1 }
                else if stage == "audio" { audio += 1 }
                else if stage == "trim" { trims += 1 }
                else if stage == "marker" { markers += 1 }
                if let id = UUID(uuidString: obj["id"] as? String ?? "") {
                    DispatchQueue.main.async {
                        guard let i = self.items.firstIndex(where: { $0.id == id }) else { return }
                        if ok {
                            if stage == "audio" { self.items[i].audioDone = true }
                            if stage == "trim" { self.items[i].trimDone = true }
                            if stage == "marker" { self.items[i].markerDone = true }
                        } else {
                            let names = ["audio": "Audio", "trim": "Trim", "marker": "Marker"]
                            let what = names[stage] ?? "Step"
                            let old = self.items[i].failNote
                            let line = "\(what) failed: \(message)."
                            self.items[i].failNote = old.isEmpty ? line : old + " " + line
                        }
                        self.items[i].importOK = self.items[i].failNote.isEmpty
                        self.items[i].importState = Model.describe(self.items[i])
                    }
                }
            }
        }
        if let p = problem { return (0, 0, 0, 0, p) }
        if fatal == nil && !sawDone { fatal = "The scripting helper stopped early (see the log)" }
        return (audio, trims, markers, failed, fatal)
    }

    // Call on a background thread. College tag audio for every base that is in, on one stereo track,
    // under its base. When a base has more than one school, the extra schools go on playlists of that
    // track: the first school of every base ends up on the main playlist (the one Pro Tools shows),
    // the second schools on "<track>.01", the third on "<track>.02".
    // Pro Tools' scripting service can't make a playlist, so the app selects the track and presses
    // Control+\ (New Playlist); the helper then names the playlist and spots the tags onto it.
    // The playlists are filled top layer first, so the run ends on the main playlist without switching.
    private func placeTags(session: URL, ids: [UUID], delay d: Double) -> (placed: Int, playlists: Int, failed: Int, fatal: String?) {
        let ptx = ((try? FileManager.default.contentsOfDirectory(atPath: session.path)) ?? [])
            .filter { $0.lowercased().hasSuffix(".ptx") && !$0.hasPrefix(".") }
            .map { ($0 as NSString).deletingPathExtension }
        let track = Model.tagAudioTrackName

        // layers[k] = the (k+1)th school of every base that has one and still needs it
        var layers: [[[String: String]]] = []
        var anyDone = false
        PT.onMain {
            anyDone = self.items.contains { $0.tags.contains { $0.done } } || self.tagTrackInUse
            for it in self.items where ids.contains(it.id) && it.imported {
                // a school already on the main playlist keeps that place
                var k = it.tags.contains(where: { $0.done && $0.playlist == track }) ? 1 : 0
                for t in it.tags where !t.done && !t.tc.isEmpty {
                    guard let file = self.tagCopy(t) else { continue }
                    while layers.count <= k { layers.append([]) }
                    layers[k].append(["id": t.id.uuidString, "file": file.path, "tag_tc": t.tc, "tag_end_tc": t.endTC])
                    k += 1
                }
            }
        }
        if layers.allSatisfy({ $0.isEmpty }) { return (0, 0, 0, nil) }

        var placedIDs = Set<UUID>()
        var failedIDs = Set<UUID>()
        var fatal: String? = nil
        var problems: [String] = []

        func tagIDs(_ layer: [[String: String]]) -> [UUID] { layer.compactMap { UUID(uuidString: $0["id"] ?? "") } }
        func fail(_ list: [UUID], _ message: String) {
            let fresh = list.filter { !failedIDs.contains($0) }
            failedIDs.formUnion(fresh)
            DispatchQueue.main.async { for tid in fresh { self.setTagResult(tid, ok: false, playlist: "", message: message) } }
        }

        // Playlists are only made in a run that starts with no college tags placed, so nothing already
        // placed moves. The rest are listed for doing by hand.
        if layers.count > 1 && anyDone {
            for layer in layers.dropFirst() {
                fail(tagIDs(layer), "not placed: another school is already on this base; add this one on a playlist by hand")
            }
            layers = Array(layers.prefix(1))
        }
        if layers[0].isEmpty {
            // only extra schools were left, and they can't be placed this run
            return (0, 0, failedIDs.count, nil)
        }

        func run(_ plan: [String: Any], cancellable: Bool = true) -> [String: Any]? {
            guard let url = writePlan(plan) else { fatal = "Could not write the plan for the scripting helper"; return nil }
            defer { try? FileManager.default.removeItem(at: url) }
            var done: [String: Any]? = nil
            let problem = runHelper(["tags", url.path], cancellable: cancellable) { obj in
                let event = obj["event"] as? String ?? ""
                let message = obj["message"] as? String ?? ""
                if event == "status" {
                    DispatchQueue.main.async { self.status = message }
                } else if event == "fatal" {
                    fatal = message
                } else if event == "done" {
                    done = obj
                } else if event == "item", let tid = UUID(uuidString: obj["id"] as? String ?? "") {
                    let ok = obj["ok"] as? Bool ?? false
                    let list = obj["playlist"] as? String ?? ""
                    if ok { placedIDs.insert(tid); failedIDs.remove(tid) } else { placedIDs.remove(tid); failedIDs.insert(tid) }
                    DispatchQueue.main.async { self.setTagResult(tid, ok: ok, playlist: list, message: message) }
                }
            }
            if let p = problem { fatal = p }
            if fatal == nil && done == nil { fatal = "The scripting helper stopped early (see the log)" }
            return fatal == nil ? done : nil
        }
        func playlistName(_ k: Int) -> String { k == 0 ? track : String(format: "%@.%02d", track, k) }

        let base: [String: Any] = ["session_dir": session.path, "expected_sessions": ptx, "track": track,
                                   "after": [Model.audioTrackName]]
        let top = layers.count - 1
        DispatchQueue.main.async { self.status = "Placing college tags on \(track)..." }
        var first = base
        first["step"] = "first"
        first["items"] = layers[top]
        if top > 0 { first["rename_to"] = playlistName(top) }
        guard let started = run(first) else {
            for layer in layers { fail(tagIDs(layer).filter { !placedIDs.contains($0) }, "not placed (see the status line)") }
            return (placedIDs.count, 0, failedIDs.count, fatal)
        }
        let trackID = started["track_id"] as? String ?? ""
        var playlists = 0

        if top > 0 {
            for k in stride(from: top - 1, through: 0, by: -1) {
                var made = !cancelled
                if cancelled && fatal == nil { fatal = "Cancelled" }
                if made {
                    var select = base
                    select["step"] = "select"
                    select["name"] = playlistName(k + 1)
                    made = run(select) != nil
                }
                if made {
                    PT.activate()
                    _ = PT.wait(3, until: { PT.isFront() })
                    do { try PT.newPlaylist(delay: d) } catch { fatal = error.localizedDescription; made = false }
                }
                if made {
                    var next = base
                    next["step"] = "next"
                    next["track_id"] = trackID
                    next["old_name"] = playlistName(k + 1)
                    next["name"] = playlistName(k)
                    next["items"] = layers[k]
                    made = run(next) != nil
                }
                if made {
                    playlists += 1
                    continue
                }
                // No playlist (or cancelled): the playlist showing is named Base College Tag Audio again,
                // what went on it comes off, and the first schools go on. Not cancellable, so the track
                // is never left renamed.
                let why = fatal ?? "Pro Tools did not make a playlist"
                problems.append(why)
                fatal = nil
                var recover = base
                recover["step"] = "recover"
                recover["track_id"] = trackID
                recover["old_name"] = playlistName(k + 1)
                recover["clear_if_same"] = layers[k + 1]
                recover["clear_if_new"] = k > 0 ? layers[k] : []
                recover["items"] = layers[0]
                if let r = run(recover, cancellable: false), r["made_playlist"] as? Bool == true { playlists += 1 }
                if let f = fatal { problems.append("putting the first schools back: \(f)") }
                fatal = nil
                if k > 0 {
                    var left: [UUID] = []
                    for layer in layers[1...k] { left += tagIDs(layer) }
                    fail(left.filter { !placedIDs.contains($0) },
                         "not placed: Pro Tools did not make a playlist for it (\(why)). Add it on a playlist by hand")
                }
                break
            }
        }
        if !problems.isEmpty { fatal = problems.joined(separator: "; ") }
        return (placedIDs.count, playlists, failedIDs.count, fatal)
    }

    private func setTagResult(_ tagID: UUID, ok: Bool, playlist: String, message: String) {
        for i in items.indices {
            guard let j = items[i].tags.firstIndex(where: { $0.id == tagID }) else { continue }
            if ok {
                items[i].tags[j].done = true
                items[i].tags[j].playlist = playlist
            } else {
                items[i].tags[j].done = false
                let line = "\(items[i].tags[j].name) tag: \(message)."
                items[i].failNote = items[i].failNote.isEmpty ? line : items[i].failNote + " " + line
            }
            items[i].importOK = items[i].failNote.isEmpty
            items[i].importState = Model.describe(items[i])
            return
        }
    }

    // Read-only check that Pro Tools answers its scripting service.
    func testScripting() {
        busy = true
        status = "Asking Pro Tools' scripting service..."
        DispatchQueue.global(qos: .userInitiated).async {
            var summary = ""
            let problem = self.runHelper(["probe"]) { obj in
                let event = obj["event"] as? String ?? ""
                if event == "fatal" {
                    summary = obj["message"] as? String ?? "Pro Tools did not answer"
                } else if event == "probe" {
                    let version = (obj["ptsl_version"] as? [Int] ?? []).map { String($0) }.joined(separator: ".")
                    let session = obj["session"] as? String ?? ""
                    let count = obj["track_count"] as? Int ?? 0
                    let names = obj["tracks"] as? [String] ?? []
                    let has = names.contains(Model.audioTrackName)
                    summary = "Pro Tools scripting OK (version \(version)). Session \"\(session)\", \(count) tracks. "
                        + (has ? "\(Model.audioTrackName) already exists." : "\(Model.audioTrackName) will be created.")
                }
            }
            let text = problem ?? (summary.isEmpty ? "Pro Tools did not answer (see the log)" : summary)
            DispatchQueue.main.async {
                self.status = text
                self.busy = false
            }
        }
    }
}

// MARK: - Views

// Step 2 row: pick which file each base uses.
struct ItemRow: View {
    @Binding var item: BaseItem
    let header: Bool
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if header {
                Text(item.model.uppercased()).font(.caption.weight(.semibold)).tracking(2).foregroundColor(.secondary).padding(.top, 6)
            }
            HStack(alignment: .top, spacing: 8) {
                Toggle("", isOn: $item.include).labelsHidden().disabled(item.chosen == nil || running || item.imported)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.label).font(.body.weight(.medium))
                    if item.candidates.count > 1 || item.status == .guess {
                        Picker("", selection: $item.chosen) {
                            ForEach(item.candidates, id: \.url) { c in
                                Text(c.url.lastPathComponent + (c.score > 0 ? "  (\(c.score)%)" : "")).tag(Optional(c.url))
                            }
                        }.labelsHidden().disabled(running)
                    }
                    Text(item.chosen?.path ?? "No file found").font(.caption2).foregroundColor(.secondary)
                        .lineLimit(2).truncationMode(.middle)
                    ForEach($item.tags) { $tag in
                        TagRow(tag: $tag, running: running)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(item.status.label).font(.caption).foregroundColor(item.status.color)
                    Text("\(item.scriptCount) script\(item.scriptCount == 1 ? "" : "s")").font(.caption2).foregroundColor(.secondary)
                }.frame(width: 130, alignment: .trailing)
            }
        }
    }
}

// Step 2: one college tag under its base, with a menu when the file isn't certain.
struct TagRow: View {
    @Binding var tag: CollegeTag
    let running: Bool

    private var title: String {
        var t = "College tag: " + (tag.school.isEmpty ? "school not named in the script" : tag.school)
        if !tag.code.isEmpty { t += " (\(tag.code))" }
        return t
    }

    // Step 3 line for a tag: its file and how the copy went.
    static func copyLine(_ t: CollegeTag) -> String {
        var line = "\(t.name) tag: " + (t.chosen?.lastPathComponent ?? "none chosen")
        if !t.copyState.isEmpty { line += "  -  " + t.copyState }
        return line
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "graduationcap").foregroundColor(.accentColor)
                Text(title)
                    .font(.callout)
                Text(tag.status.label).font(.caption).foregroundColor(tag.status.color)
            }
            if tag.candidates.count > 1 || tag.status == .guess {
                Picker("", selection: $tag.chosen) {
                    ForEach(tag.candidates, id: \.url) { c in
                        Text(c.url.deletingLastPathComponent().lastPathComponent + " / " + c.url.lastPathComponent).tag(Optional(c.url))
                    }
                }.labelsHidden().disabled(running)
            }
            Text(tag.chosen?.path ?? "No college tag file found in NCAA COLLEGE TAGS").font(.caption2)
                .foregroundColor(tag.chosen == nil ? .red : .secondary)
                .lineLimit(2).truncationMode(.middle)
        }
        .padding(.top, 2)
    }
}

// Step 3 row: what is happening to each chosen base.
struct StateRow: View {
    let item: BaseItem
    let tc: String
    let state: String
    let ok: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if !tc.isEmpty {
                Text(tc).font(.system(.callout, design: .monospaced)).frame(width: 96, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.label).font(.body.weight(.medium))
                Text(item.chosen?.lastPathComponent ?? "").font(.caption2).foregroundColor(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if !state.isEmpty {
                    Text(state).font(.caption).foregroundColor(ok ? .green : .red)
                }
                ForEach(item.tags) { t in
                    Text(TagRow.copyLine(t))
                        .font(.caption2).foregroundColor(t.chosen == nil || !t.copyOK ? Color.red : Color.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
        }
    }
}

// Step 5 row: the time picture starts, the marker name (editable), where the clip goes, and what has been done.
struct ImportRow: View {
    @Binding var item: BaseItem
    let tc: String
    let running: Bool
    let markers: Bool
    let already: String  // when this base's video is already in the session, where

    // Only shown while the plan matches the time on this row.
    private var planned: Bool { item.imported || (!item.startTC.isEmpty && item.markTC == tc) }

    private var planLine: String {
        guard planned, item.planOK else { return "" }
        var line: String
        if item.startTC == item.markTC {
            line = "File starts on \(item.markTC)"
        } else {
            line = "Clip starts \(item.startTC)"
            if !item.trimTC.isEmpty { line += " · 2-pop \(item.trimTC)" }
            line += " · picture \(item.markTC)"
        }
        return line
    }

    // One line per college tag: where it goes and on which playlist.
    private var tagLines: [(text: String, warn: Bool)] {
        var out: [(text: String, warn: Bool)] = []
        for (n, t) in item.tags.enumerated() {
            if t.chosen == nil {
                out.append(("\(t.name) tag: none chosen (step 2), so it won't go in", true))
                continue
            }
            let list = n == 0 ? "main playlist" : String(format: "playlist .%02d", n)
            var text = "\(t.name) tag"
            if planned && !t.tc.isEmpty { text += " at \(t.tc)" }
            text += t.done ? " · on \(t.playlist.isEmpty ? list : t.playlist)" : " · \(list)"
            if planned && !t.note.isEmpty { text += " · " + t.note }
            out.append((text, planned && !t.note.isEmpty))
        }
        return out
    }

    private var fileLine: String {
        let file = item.chosen?.lastPathComponent ?? ""
        return markers ? item.label + "  ·  " + file : file
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(tc).font(.system(.callout, design: .monospaced)).frame(width: 96, alignment: .leading)
                .padding(.top, markers ? 3 : 0)
            VStack(alignment: .leading, spacing: 3) {
                if markers {
                    HStack(spacing: 6) {
                        Image(systemName: item.markerDone ? "bookmark.fill" : "bookmark")
                            .font(.caption).foregroundColor(item.markerDone ? .green : .secondary)
                            .help("Marker name")
                        TextField("Marker name", text: $item.markerName)
                            .textFieldStyle(.roundedBorder)
                            .disabled(running || item.markerDone)
                    }
                } else {
                    Text(item.label).font(.body.weight(.medium))
                }
                Text(fileLine)
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                if !planLine.isEmpty {
                    Text(planLine).font(.system(.caption, design: .monospaced)).foregroundColor(.secondary)
                }
                if planned && !item.planNote.isEmpty {
                    Text(item.planNote).font(.caption).foregroundColor(.orange)
                }
                if !already.isEmpty {
                    Text("This base is already in the session at \(already). Untick it if you don't need it again.")
                        .font(.caption).foregroundColor(.orange)
                }
                ForEach(Array(tagLines.enumerated()), id: \.offset) { _, line in
                    Text(line.text).font(.caption).foregroundColor(line.warn ? .orange : .accentColor)
                }
                if !item.importState.isEmpty {
                    Text(item.importState).font(.caption).foregroundColor(item.importOK ? .green : .red)
                }
            }
            Spacer()
        }
    }
}

struct ContentView: View {
    @StateObject private var m = Model()
    // Observing these re-renders the timecodes when Settings change.
    @AppStorage("startHour") private var startHour = 1
    @AppStorage("stepMinutes") private var stepMinutes = 30
    @AppStorage("firstOnly") private var firstOnly = false
    @AppStorage("audioMode") private var audioMode = "one"
    @AppStorage("trimToPop") private var trimToPop = true
    @AppStorage("addMarkers") private var addMarkers = true

    var body: some View {
        VStack(spacing: 12) {
            header
            stepBar
            Divider()
            Group {
                if m.step == 1 {
                    stepScripts
                } else if m.step == 2 {
                    stepAssets
                } else if m.step == 3 {
                    stepCopy
                } else if m.step == 4 {
                    stepTracks
                } else {
                    stepImport
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

            if m.busy || m.progress > 0 { ProgressView(value: m.progress) }
            Text(m.status).font(.callout).foregroundColor(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: .infinity)
            footer
        }
        .padding(16)
        .frame(minWidth: 760, minHeight: 820)
    }

    // MARK: chrome

    private var header: some View {
        VStack(spacing: 8) {
            if let url = Bundle.main.url(forResource: "nissan_logo", withExtension: "png"),
               let img = NSImage(contentsOf: url) {
                Image(nsImage: img)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(height: 64)
                    .foregroundColor(.primary)
            }
            Text("TAGGING PREP")
                .font(.system(size: 17, weight: .medium).width(.expanded))
                .tracking(3)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .topTrailing) {
            Button {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            } label: { Image(systemName: "gearshape") }
            .buttonStyle(.borderless)
            .help("Settings")
        }
    }

    private var stepBar: some View {
        HStack(spacing: 6) {
            ForEach(1...5, id: \.self) { n in
                Button { m.go(to: n) } label: {
                    HStack(spacing: 6) {
                        Text("\(n)").font(.caption.weight(.bold)).foregroundColor(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(n == m.step ? Color.accentColor : Color.secondary.opacity(0.5)))
                        Text(Model.stepNames[n - 1]).font(.callout.weight(n == m.step ? .semibold : .regular))
                    }
                    .padding(.vertical, 5).padding(.horizontal, 8)
                    .background(RoundedRectangle(cornerRadius: 7).fill(n == m.step ? Color.accentColor.opacity(0.15) : Color.clear))
                }
                .buttonStyle(.plain)
                .disabled(m.busy || !m.reachable(n))
                .opacity(m.reachable(n) ? 1 : 0.45)
                if n < 5 {
                    Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Back") { m.go(to: m.step - 1) }.disabled(m.busy || m.step == 1)
            Spacer()
            if m.canCancel { Button("Cancel") { m.cancel() } }
            Spacer()
            if m.step < 5 {
                Button("Next: \(Model.stepNames[m.step])") { m.go(to: m.step + 1) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(m.busy || !m.ready(m.step))
            }
        }
    }

    // MARK: step 1 - scripts

    private var stepScripts: some View {
        VStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .foregroundColor(m.targeted ? .accentColor : .secondary)
                    .background(RoundedRectangle(cornerRadius: 12).fill(m.targeted ? Color.accentColor.opacity(0.1) : Color.clear))
                VStack(spacing: 8) {
                    Image(systemName: "doc.on.doc").font(.system(size: 30))
                    Text("Drop a folder of .docx scripts here")
                    Button("Choose Scripts…") { m.chooseScripts() }.disabled(m.busy)
                }.padding(8)
            }
            .frame(height: 150)
            .onDrop(of: ["public.file-url"], isTargeted: $m.targeted, perform: m.handleDrop)

            if !m.scripts.isEmpty {
                HStack {
                    Text("Scripts (\(m.scripts.count))").font(.headline)
                    Spacer()
                    Button("Clear") { m.clear() }.disabled(m.busy)
                }
                List(m.scripts) { s in
                    HStack(spacing: 10) {
                        Text(s.isci.isEmpty ? "no ISCI" : s.isci).font(.system(.body, design: .monospaced))
                            .frame(width: 110, alignment: .leading)
                        Text(s.length).frame(width: 36, alignment: .leading)
                        Text(s.baseCode.isEmpty ? "no base" : s.baseCode).font(.system(.body, design: .monospaced))
                            .foregroundColor(s.baseCode.isEmpty ? .red : .secondary)
                            .frame(width: 110, alignment: .leading)
                        Text(s.spot).lineLimit(1)
                        if s.college {
                            Text("+ \(s.tagLabel.isEmpty ? "college" : s.tagLabel) tag").font(.callout).foregroundColor(.accentColor).lineLimit(1)
                        }
                        Spacer()
                        if !s.notes.isEmpty {
                            Text(s.notes.joined(separator: "; ")).font(.caption).foregroundColor(.orange).lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    // MARK: step 2 - find assets

    private var stepAssets: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Assets folder").font(.headline)
                    Text(m.assetsURL?.path ?? "not set").font(.caption)
                        .foregroundColor(m.assetsMissing ? .red : .secondary)
                        .lineLimit(2).truncationMode(.middle)
                    if !m.assetsSource.isEmpty && !m.assetsMissing {
                        Text(m.assetsSource).font(.caption).foregroundColor(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                if m.assetsURL?.path != Model.defaultAssetsPath {
                    Button("Use Default") { m.useDefaultAssets() }.disabled(m.busy)
                }
                Button("Change…") { m.chooseAssets() }.disabled(m.busy)
                Button("Scan Again") { m.scanAssets(live: true) }.disabled(m.busy)
                    .help("Walks the whole assets folder, without the Vault catalog")
            }
            if m.assetsMissing {
                Text("This folder can't be found. Connect the omcprod volume and click Scan Again, or choose another folder.")
                    .font(.callout).foregroundColor(.orange).frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Text("Base videos (\(m.items.count))").font(.headline)
                Spacer()
                Button("Copy Plan") { m.copyPlan() }.disabled(m.selectedCount == 0)
            }
            List {
                ForEach($m.items) { $item in
                    ItemRow(item: $item, header: m.isFirstInSection(item.id), running: m.busy)
                }
            }
        }
    }

    // MARK: step 3 - copy to session

    private var stepCopy: some View {
        VStack(spacing: 10) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pro Tools session folder").font(.headline)
                    Text((m.sessionURL?.path ?? "not chosen yet") + (m.sessionNote.isEmpty ? "" : "  (\(m.sessionNote))"))
                        .font(.caption).foregroundColor(.secondary).lineLimit(2).truncationMode(.middle)
                }
                Spacer()
                Button(m.sessionURL == nil ? "Choose Session Folder…" : "Change…") { m.chooseSession() }.disabled(m.busy)
            }
            HStack {
                Text("Videos to copy (\(m.neededFiles.count))").font(.headline)
                Spacer()
                Text("\(m.copiedCount) of \(m.neededFiles.count) are in the session's Assets folder")
                    .font(.callout).foregroundColor(.secondary)
            }
            List {
                ForEach(m.items.filter { $0.include && $0.chosen != nil }) { item in
                    StateRow(item: item, tc: "", state: item.copyState, ok: item.copyOK)
                }
            }
            Button("Copy \(m.neededFiles.count) into Session/Assets") { m.startCopy() }
                .disabled(m.busy || m.sessionURL == nil || m.selectedCount == 0)
            Text("Copies only. The originals in the assets folder are never moved or changed.")
                .font(.caption).foregroundColor(.secondary)
        }
    }

    // MARK: step 4 - create tracks

    private var stepTracks: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Tracks (\(m.tracks.count))").font(.headline)
                Spacer()
                Text("One blank track per script, named with its ISCI").font(.callout).foregroundColor(.secondary)
            }
            List {
                ForEach($m.tracks) { $t in
                    HStack {
                        if t.created { Image(systemName: "checkmark.circle.fill").foregroundColor(.green) }
                        TextField("Track name", text: $t.name).disabled(m.busy || t.created)
                        Button {
                            m.tracks.removeAll { $0.id == t.id }
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .disabled(m.busy)
                    }
                }
            }
            Button("Create \(m.pendingTracks) Tracks in Pro Tools") { m.startTracks() }
                .disabled(m.busy || m.pendingTracks == 0)
            Text("In Pro Tools, select the track you want the new ones to go below, then click Create. Leave the keyboard and mouse alone while it runs.")
                .font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
        }
    }

    // MARK: step 5 - import videos

    private var audioSummary: String {
        var parts: [String] = []
        if audioMode == "each" { parts.append("Audio: a new track per video") }
        else if audioMode == "none" { parts.append("Audio: not imported") }
        else { parts.append("Audio on \(Model.audioTrackName)") }
        parts.append(trimToPop ? "trimmed to the 2-pop" : "not trimmed")
        parts.append(addMarkers ? "markers on" : "no markers")
        return parts.joined(separator: " · ")
    }

    private var stepImport: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Base videos to import (\(m.selectedCount))").font(.headline)
                Spacer()
                Text(audioSummary).font(.callout).foregroundColor(.secondary)
            }
            if !m.layoutNote.isEmpty {
                Text(m.layoutNote).font(.caption).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            List {
                ForEach($m.items) { $item in
                    if item.include && item.chosen != nil {
                        ImportRow(item: $item,
                                  tc: item.imported && !item.markTC.isEmpty ? item.markTC : m.timecode(for: item.id),
                                  running: m.busy, markers: addMarkers, already: m.alreadyIn(item))
                    }
                }
            }
            HStack(spacing: 12) {
                Button("Import into Pro Tools") { m.startImport() }
                    .disabled(m.busy || m.sessionURL == nil || m.selectedCount == 0)
                Toggle("First one only (test)", isOn: $firstOnly)
                Spacer()
                Button("Test Scripting") { m.testScripting() }.disabled(m.busy)
                    .help("Read-only check that Pro Tools answers its scripting service")
                Button("Show Log") { m.revealLog() }
            }
            Text("The time on each row is where picture starts; the 2-pop sits two seconds before it. Have the session's Edit window open in Pro Tools and leave the keyboard and mouse alone while it runs.")
                .font(.caption).foregroundColor(.secondary).multilineTextAlignment(.center)
        }
    }
}

struct SettingsView: View {
    @AppStorage("startHour") private var startHour = 1
    @AppStorage("stepMinutes") private var stepMinutes = 30
    @AppStorage("audioMode") private var audioMode = "one"
    @AppStorage("keyDelay") private var keyDelay = 0.3
    @AppStorage("trimToPop") private var trimToPop = true
    @AppStorage("findOpenSpace") private var findOpenSpace = true
    @AppStorage("addMarkers") private var addMarkers = true
    @AppStorage("useVaultCatalog") private var useVaultCatalog = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                Toggle("Find bases with the Vault catalog (faster)", isOn: $useVaultCatalog)
                Text("Step 2 reads the file list from the Vault Browser's shared catalog (read-only) instead of walking the whole assets folder, and re-checks the folders that hold the scripts' codes live. If a code isn't in it, or it's over a week old, the folder is walked as before.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Divider()
            Group {
                Stepper("First base at hour \(startHour)", value: $startHour, in: 0...9)
                Stepper("Spacing between bases: \(stepMinutes) min", value: $stepMinutes, in: 5...60, step: 5)
                Text("The first frame of picture of each base lands on this grid, in list order (grouped by car model): 01:00:00:00, 01:30:00:00, 02:00:00:00... The 2-pop sits two seconds before it.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Divider()
            Group {
                Toggle("Use open space: skip slots that already hold something in the session", isOn: $findOpenSpace)
                Text("Step 5 reads the session first, so going back to a session puts new bases in the free slots instead of on top of the ones already there.")
                    .font(.caption).foregroundColor(.secondary)
                Toggle("Trim each spot up to its 2-pop (video and audio)", isOn: $trimToPop)
                Toggle("Add a marker where picture starts (car name and spot title)", isOn: $addMarkers)
                Text("A base with no 2-pop goes in with its first frame on the grid time and is not trimmed. Marker names can be edited in step 5.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Divider()
            Group {
                Picker("Audio from the base videos", selection: $audioMode) {
                    Text("All on one stereo track (\(Model.audioTrackName))").tag("one")
                    Text("A new track per video").tag("each")
                    Text("Don't import audio").tag("none")
                }
                .pickerStyle(.radioGroup)
                Text("Audio is only trimmed with the one-track option. Audio, trims and markers use Pro Tools' scripting service on this Mac; videos go in by keystrokes.")
                    .font(.caption).foregroundColor(.secondary)
            }
            Divider()
            HStack {
                Text("Key delay")
                Slider(value: $keyDelay, in: 0.1...1.0)
                Text(String(format: "%.1fs", keyDelay)).monospacedDigit().frame(width: 40)
            }
            Text("Pause between keystrokes sent to Pro Tools. Raise it if tracks are skipped, names come out wrong, or an import step is missed.")
                .font(.caption).foregroundColor(.secondary)
        }
        .padding(20)
        .frame(width: 460)
    }
}

@main
struct NissanTaggingPrepApp: App {
    var body: some Scene {
        WindowGroup("Nissan Tagging Prep") { ContentView() }
        Settings { SettingsView() }
    }
}
