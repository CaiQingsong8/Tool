import AppKit
import ApplicationServices
import QuartzCore
import Foundation

// MARK: - LRC Models & Parser

struct LyricLine {
    let time: TimeInterval
    let text: String
}

struct LyricCandidate {
    let source: String
    let title: String
    let artist: String
    let lines: [LyricLine]
}

func parseLRC(_ raw: String) -> [LyricLine] {
    var result: [LyricLine] = []
    let pattern = #"\[(\d{1,2}):(\d{2})(?:[\.:](\d{1,3}))?\]"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

    for rawLine in raw.components(separatedBy: .newlines) {
        let ns = rawLine as NSString
        let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { continue }
        let lastEnd = matches.last!.range.location + matches.last!.range.length
        var text = ns.substring(from: lastEnd).trimmingCharacters(in: .whitespacesAndNewlines)
        text = text
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
        if text.isEmpty { continue }
        // Skip LRCX metadata/tag attachment lines like [tt], [tr:...], [bg]
        if text.hasPrefix("[tt]") || text.hasPrefix("[tr") || text.hasPrefix("[bg") || text.hasPrefix("[ts") {
            continue
        }
        // Filter out pure credit/ad lines
        let skipPrefixes = ["作词", "作曲", "编曲", "词（", "曲（", "编曲（", "项目统筹", "策划推广", "营销执行", "联合营销", "联合宣推", "监制", "出品", "制作人", "混音", "母带", "录音"]
        if skipPrefixes.contains(where: { text.hasPrefix($0) }) || text.contains("未经著作权人许可") {
            continue
        }
        for m in matches {
            let min = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let sec = Double(ns.substring(with: m.range(at: 2))) ?? 0
            var frac: Double = 0
            if m.range(at: 3).location != NSNotFound {
                let s = ns.substring(with: m.range(at: 3))
                if s.count == 2 {
                    frac = (Double(s) ?? 0) / 100.0
                } else if s.count == 3 {
                    frac = (Double(s) ?? 0) / 1000.0
                } else {
                    frac = (Double(s) ?? 0) / 10.0
                }
            }
            result.append(LyricLine(time: min * 60 + sec + frac, text: text))
        }
    }
    return result.sorted { $0.time < $1.time }
}

// MARK: - Multi-Source Lyric Fetcher (Kugou + QQ + NetEase + LRCLIB, 3-Tier Matching)

final class LyricFetcher {
    private var cache: [String: [LyricCandidate]] = [:]
    private let queue = DispatchQueue(label: "lyric.fetcher", qos: .userInitiated)

    func findLocalLyricsX(title: String, artist: String) -> (candidate: LyricCandidate, path: String, mtime: Date)? {
        let dir = (NSHomeDirectory() as NSString).appendingPathComponent("Music/LyricsX")
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: dir) else { return nil }

        let normTitle = normalize(cleanQuery(title))
        let normRawTitle = normalize(title)
        let normArtist = normalize(artist)
        guard !normTitle.isEmpty || !normRawTitle.isEmpty else { return nil }

        var scored: [(score: Int, path: String, mtime: Date, name: String)] = []
        for f in files {
            let lower = f.lowercased()
            guard lower.hasSuffix(".lrcx") || lower.hasSuffix(".lrc") else { continue }
            let base = (f as NSString).deletingPathExtension
            let parts = base.components(separatedBy: " - ")
            let fTitle = parts.first ?? base
            let fArtist = parts.count > 1 ? parts.dropFirst().joined(separator: " - ") : ""

            let nft = normalize(fTitle)
            let nfct = normalize(cleanQuery(fTitle))
            let nfa = normalize(fArtist)

            var score = 0
            if nft == normRawTitle && !normRawTitle.isEmpty {
                score += 100
            } else if nfct == normTitle && !normTitle.isEmpty {
                score += 80
            } else if (!normTitle.isEmpty && (nft.contains(normTitle) || normTitle.contains(nfct))) {
                score += 40
            } else {
                continue
            }

            if !normArtist.isEmpty && !nfa.isEmpty {
                if nfa == normArtist || nfa.contains(normArtist) || normArtist.contains(nfa) {
                    score += 50
                }
            }

            let fullPath = (dir as NSString).appendingPathComponent(f)
            let attrs = try? fm.attributesOfItem(atPath: fullPath)
            let mtime = (attrs?[.modificationDate] as? Date) ?? .distantPast
            scored.append((score, fullPath, mtime, base))
        }

        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.mtime > b.mtime
        }

        for item in scored {
            guard let content = try? String(contentsOfFile: item.path, encoding: .utf8) else { continue }
            let parsed = parseLRC(content)
            if !parsed.isEmpty {
                return (LyricCandidate(source: "LyricsX本地", title: item.name, artist: "", lines: parsed), item.path, item.mtime)
            }
        }
        return nil
    }

    func fetch(title: String, artist: String, duration: TimeInterval, bundleId: String, completion: @escaping ([LyricCandidate]) -> Void) {
        let key = "\(bundleId)||\(title)||\(artist)"
        if let cached = cache[key], !cached.isEmpty {
            completion(cached)
            return
        }
        queue.async {
            let cleanTitle = self.cleanQuery(title)
            var candidates: [LyricCandidate] = []
            var seenKeys = Set<String>()

            func appendUnique(_ list: [LyricCandidate]) {
                for c in list {
                    let k = "\(c.source)|\(c.title)|\(c.artist)|\(c.lines.count)"
                    if !c.lines.isEmpty && !seenKeys.contains(k) {
                        seenKeys.insert(k)
                        candidates.append(c)
                    }
                }
            }

            let queriesWithArtist = Array(Set([
                "\(title) \(artist)".trimmingCharacters(in: .whitespaces),
                "\(cleanTitle) \(artist)".trimmingCharacters(in: .whitespaces)
            ])).filter { !$0.isEmpty }

            let titleQueries = Array(Set([title, cleanTitle])).filter { !$0.isEmpty }

            // Order sources by the currently playing app (own platform first!)
            let sourceOrder: [String]
            if bundleId.lowercased().contains("qqmusic") {
                sourceOrder = ["qq", "kugou", "netease"]
            } else if bundleId.lowercased().contains("netease") || bundleId.lowercased().contains("163") {
                sourceOrder = ["netease", "qq", "kugou"]
            } else {
                sourceOrder = ["kugou", "qq", "netease"]
            }

            func runSource(_ src: String, keyword: String, tier: Int) {
                switch src {
                case "qq":
                    appendUnique(self.searchQQ(keyword: keyword, targetTitle: cleanTitle, targetArtist: artist, durationSec: duration, tier: tier))
                case "netease":
                    appendUnique(self.searchNetEase(keyword: keyword, targetTitle: cleanTitle, targetArtist: artist, durationSec: duration, tier: tier))
                default:
                    appendUnique(self.searchKugou(keyword: keyword, targetTitle: cleanTitle, targetArtist: artist, durationSec: duration, tier: tier))
                }
            }

            // Tier 1: Exact Title + Artist match (own platform first!)
            for src in sourceOrder {
                for q in queriesWithArtist {
                    runSource(src, keyword: q, tier: 1)
                    if !candidates.isEmpty { break }
                }
                if !candidates.isEmpty { break }
            }
            if candidates.isEmpty, let lrc = self.fetchLRCLib(title: cleanTitle, artist: artist) {
                let parsed = parseLRC(lrc)
                if !parsed.isEmpty {
                    appendUnique([LyricCandidate(source: "LRCLIB", title: cleanTitle, artist: artist, lines: parsed)])
                }
            }

            // Tier 2: Cover / DJ fallback (Cleaned title matches + duration within 30s)
            if candidates.isEmpty && !cleanTitle.isEmpty {
                for src in sourceOrder {
                    for q in titleQueries {
                        runSource(src, keyword: q, tier: 2)
                        if !candidates.isEmpty { break }
                    }
                    if !candidates.isEmpty { break }
                }
            }

            // Tier 3: Broad title fallback
            if candidates.isEmpty && !cleanTitle.isEmpty {
                for src in sourceOrder {
                    for q in titleQueries {
                        runSource(src, keyword: q, tier: 3)
                        if !candidates.isEmpty { break }
                    }
                    if !candidates.isEmpty { break }
                }
            }

            DispatchQueue.main.async {
                self.cache[key] = candidates
                completion(candidates)
            }
        }
    }

    private func cleanQuery(_ s: String) -> String {
        var res = s
        let patterns = [#"[\(（\[【].*?[\)）\]】]"#, #"\s*-\s*(DJ|Live|Remix|版).*$"#]
        for p in patterns {
            if let r = try? NSRegularExpression(pattern: p, options: .caseInsensitive) {
                res = r.stringByReplacingMatches(in: res, range: NSRange(location: 0, length: (res as NSString).length), withTemplate: "")
            }
        }
        return res.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func normalize(_ s: String) -> String {
        let lowered = s.lowercased()
        let allowed = CharacterSet.alphanumerics
        return lowered.unicodeScalars.filter { allowed.contains($0) }.map { String($0) }.joined()
    }

    private func isMatch(candTitle: String, candArtist: String, candDur: Double, targetTitle: String, targetArtist: String, targetDur: Double, tier: Int) -> Bool {
        let nt = normalize(cleanQuery(targetTitle))
        let ct = normalize(cleanQuery(candTitle))
        guard !nt.isEmpty, !ct.isEmpty else { return false }

        if tier == 1 {
            let titleOK = (ct == nt) || ct.contains(nt) || nt.contains(ct)
            guard titleOK else { return false }
            let na = normalize(targetArtist)
            if na.isEmpty { return true }
            let ca = normalize(candArtist)
            if ca.isEmpty { return false }
            if ca.contains(na) || na.contains(ca) { return true }
            let seps = CharacterSet(charactersIn: "/&、,， ")
            let targetParts = targetArtist.lowercased().components(separatedBy: seps).map { normalize($0) }.filter { $0.count >= 2 }
            let candParts = candArtist.lowercased().components(separatedBy: seps).map { normalize($0) }.filter { $0.count >= 2 }
            for tp in targetParts {
                for cp in candParts {
                    if cp == tp || cp.contains(tp) || tp.contains(cp) { return true }
                }
            }
            return false
        } else if tier == 2 {
            guard ct == nt else { return false }
            if targetDur > 10 && candDur > 10 {
                return abs(candDur - targetDur) <= 30.0
            }
            // If source API doesn't return duration (e.g. QQ smartbox), allow exact title match
            return candDur <= 0
        } else {
            return ct == nt || ct.contains(nt)
        }
    }

    private func urlEncode(_ s: String) -> String? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#%,;")
        return s.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private func httpGet(_ urlStr: String, headers: [String: String] = [:]) -> Data? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            result = data
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 5.0)
        return result
    }

    private func httpPost(_ urlStr: String, body: Data, headers: [String: String] = [:]) -> Data? {
        guard let url = URL(string: urlStr) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let sem = DispatchSemaphore(value: 0)
        var result: Data?
        URLSession.shared.dataTask(with: req) { data, _, _ in
            result = data
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 5.0)
        return result
    }

    private func searchKugou(keyword: String, targetTitle: String, targetArtist: String, durationSec: TimeInterval, tier: Int) -> [LyricCandidate] {
        guard let enc = urlEncode(keyword),
              let d1 = httpGet("http://mobilecdn.kugou.com/api/v3/search/song?format=json&keyword=\(enc)&page=1&pagesize=8"),
              let j1 = try? JSONSerialization.jsonObject(with: d1) as? [String: Any],
              let data1 = j1["data"] as? [String: Any],
              let infos = data1["info"] as? [[String: Any]] else { return [] }

        let matched = infos.filter { info in
            let sname = (info["songname"] as? String) ?? ""
            let singer = (info["singername"] as? String) ?? ""
            let dur = Double((info["duration"] as? Int) ?? 0)
            return isMatch(candTitle: sname, candArtist: singer, candDur: dur, targetTitle: targetTitle, targetArtist: targetArtist, targetDur: durationSec, tier: tier)
        }.sorted { a, b in
            abs(Double((a["duration"] as? Int) ?? 0) - durationSec) < abs(Double((b["duration"] as? Int) ?? 0) - durationSec)
        }

        var out: [LyricCandidate] = []
        for item in matched.prefix(2) {
            guard let hash = item["hash"] as? String else { continue }
            let sname = (item["songname"] as? String) ?? targetTitle
            let singer = (item["singername"] as? String) ?? ""
            let dur = (item["duration"] as? Int).map { $0 * 1000 } ?? max(Int(durationSec * 1000), 180000)
            guard let d2 = httpGet("http://krcs.kugou.com/search?ver=1&man=yes&client=mobi&keyword=\(enc)&duration=\(dur)&hash=\(hash)"),
                  let j2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any],
                  let cands = j2["candidates"] as? [[String: Any]],
                  let cand = cands.first,
                  let id = cand["id"] as? String,
                  let key = cand["accesskey"] as? String,
                  let d3 = httpGet("http://lyrics.kugou.com/download?ver=1&client=pc&id=\(id)&accesskey=\(key)&fmt=lrc&charset=utf8"),
                  let j3 = try? JSONSerialization.jsonObject(with: d3) as? [String: Any],
                  let b64 = j3["content"] as? String,
                  let raw = Data(base64Encoded: b64),
                  let text = String(data: raw, encoding: .utf8) else { continue }
            let parsed = parseLRC(text)
            if !parsed.isEmpty {
                out.append(LyricCandidate(source: "酷狗", title: sname, artist: singer, lines: parsed))
            }
        }
        return out
    }

    private func searchQQ(keyword: String, targetTitle: String, targetArtist: String, durationSec: TimeInterval, tier: Int) -> [LyricCandidate] {
        guard let enc = urlEncode(keyword),
              let d1 = httpGet("https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?key=\(enc)&format=json", headers: ["Referer": "https://y.qq.com/"]),
              let j1 = try? JSONSerialization.jsonObject(with: d1) as? [String: Any],
              let data = j1["data"] as? [String: Any],
              let songObj = data["song"] as? [String: Any],
              let list = songObj["itemlist"] as? [[String: Any]] else { return [] }

        let matched = list.filter { item in
            let sname = (item["name"] as? String) ?? ""
            let singer = (item["singer"] as? String) ?? ""
            return isMatch(candTitle: sname, candArtist: singer, candDur: 0, targetTitle: targetTitle, targetArtist: targetArtist, targetDur: durationSec, tier: tier)
        }

        var out: [LyricCandidate] = []
        for item in matched.prefix(2) {
            guard let mid = item["mid"] as? String,
                  let d2 = httpGet("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid=\(mid)&format=json&nobase64=1", headers: ["Referer": "https://y.qq.com/"]),
                  let j2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any],
                  let lrc = j2["lyric"] as? String else { continue }
            let sname = (item["name"] as? String) ?? targetTitle
            let singer = (item["singer"] as? String) ?? ""
            let parsed = parseLRC(lrc)
            if !parsed.isEmpty {
                out.append(LyricCandidate(source: "QQ音乐原版", title: sname, artist: singer, lines: parsed))
            }
        }
        return out
    }

    private func searchNetEase(keyword: String, targetTitle: String, targetArtist: String, durationSec: TimeInterval, tier: Int) -> [LyricCandidate] {
        guard let enc = urlEncode(keyword),
              let d1 = httpGet("https://music.163.com/api/search/get?s=\(enc)&type=1&limit=8"),
              let j1 = try? JSONSerialization.jsonObject(with: d1) as? [String: Any],
              let res = j1["result"] as? [String: Any],
              let songs = res["songs"] as? [[String: Any]] else { return [] }

        let matched = songs.filter { song in
            let sname = (song["name"] as? String) ?? ""
            let singers = ((song["artists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.joined(separator: "/")
            let dur = Double((song["duration"] as? Int) ?? 0) / 1000.0
            return isMatch(candTitle: sname, candArtist: singers, candDur: dur, targetTitle: targetTitle, targetArtist: targetArtist, targetDur: durationSec, tier: tier)
        }.sorted { a, b in
            abs(Double((a["duration"] as? Int) ?? 0) / 1000.0 - durationSec) < abs(Double((b["duration"] as? Int) ?? 0) / 1000.0 - durationSec)
        }

        var out: [LyricCandidate] = []
        for song in matched.prefix(2) {
            guard let id = song["id"] as? Int,
                  let d2 = httpGet("https://music.163.com/api/song/lyric?id=\(id)&lv=1&tv=-1"),
                  let j2 = try? JSONSerialization.jsonObject(with: d2) as? [String: Any],
                  let lrc = (j2["lrc"] as? [String: Any])?["lyric"] as? String else { continue }
            let sname = (song["name"] as? String) ?? targetTitle
            let singers = ((song["artists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.joined(separator: "/")
            let parsed = parseLRC(lrc)
            if !parsed.isEmpty {
                out.append(LyricCandidate(source: "网易云", title: sname, artist: singers, lines: parsed))
            }
        }
        return out
    }

    private func fetchLRCLib(title: String, artist: String) -> String? {
        guard let t = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let a = artist.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let d = httpGet("https://lrclib.net/api/get?track_name=\(t)&artist_name=\(a)"),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let synced = j["syncedLyrics"] as? String, !synced.isEmpty else { return nil }
        return synced
    }
}

// MARK: - Artwork Color Extraction

func extractVibrantColors(from image: NSImage) -> (NSColor, NSColor) {
    let fallbackA = NSColor(calibratedHue: 0.58, saturation: 0.85, brightness: 0.45, alpha: 1.0)
    let fallbackB = NSColor(calibratedHue: 0.82, saturation: 0.80, brightness: 0.40, alpha: 1.0)
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else { return (fallbackA, fallbackB) }

    let w = rep.pixelsWide
    let h = rep.pixelsHigh
    guard w > 4, h > 4 else { return (fallbackA, fallbackB) }

    var rSum: CGFloat = 0, gSum: CGFloat = 0, bSum: CGFloat = 0, count: CGFloat = 0
    var bestSat: CGFloat = 0
    var accent = fallbackB

    let stepX = max(1, w / 12)
    let stepY = max(1, h / 12)
    for y in stride(from: 0, to: h, by: stepY) {
        for x in stride(from: 0, to: w, by: stepX) {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
            var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, a: CGFloat = 0
            c.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &a)
            if bri > 0.15 && bri < 0.95 {
                rSum += c.redComponent
                gSum += c.greenComponent
                bSum += c.blueComponent
                count += 1
                if sat > bestSat && bri > 0.25 {
                    bestSat = sat
                    accent = NSColor(calibratedHue: hue, saturation: min(1.0, max(0.75, sat)), brightness: 0.55, alpha: 1.0)
                }
            }
        }
    }
    guard count > 0 else { return (fallbackA, fallbackB) }
    let avg = NSColor(calibratedRed: rSum / count, green: gSum / count, blue: bSum / count, alpha: 1.0)
    var h1: CGFloat = 0, s1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
    avg.getHue(&h1, saturation: &s1, brightness: &b1, alpha: &a1)
    let primary = NSColor(calibratedHue: h1, saturation: min(0.95, max(0.65, s1 * 1.25)), brightness: 0.36, alpha: 1.0)
    let secondary: NSColor
    if bestSat > 0.3 {
        secondary = accent
    } else {
        secondary = NSColor(calibratedHue: fmod(h1 + 0.14, 1.0), saturation: 0.85, brightness: 0.45, alpha: 1.0)
    }
    return (primary, secondary)
}

// MARK: - System Volume Helper (Zero-permission, always works)

func adjustSystemVolume(delta: Int) {
    DispatchQueue.global(qos: .userInitiated).async {
        let script = """
        set v to output volume of (get volume settings)
        set nv to v + (\(delta))
        if nv < 0 then set nv to 0
        if nv > 100 then set nv to 100
        set volume output volume nv
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }
}

// MARK: - Foreground Lyric Canvas (always above background gradient)

final class LyricCanvasView: NSView {
    var currentFontSize: CGFloat = 18.0 { didSet { needsDisplay = true } }
    var currentLineText: String = "等待播放音乐…" { didSet { if oldValue != currentLineText { needsDisplay = true } } }
    var nextLineText: String = "" { didSet { if oldValue != nextLineText { needsDisplay = true } } }
    var lineProgress: CGFloat = 0.0 { didSet { needsDisplay = true } }
    var highlightColor = NSColor(calibratedRed: 0.25, green: 1.0, blue: 0.92, alpha: 1.0)
    var highlightColor2 = NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.35, alpha: 1.0)

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)

        let leftStart: CGFloat = 60.0
        let rightPad: CGFloat = 12.0
        let availW = bounds.width - leftStart - rightPad
        guard availW > 80 else { return }

        let curFont = NSFont.systemFont(ofSize: currentFontSize, weight: .bold)
        let nextFont = NSFont.systemFont(ofSize: max(12.0, currentFontSize - 4.0), weight: .medium)

        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: curFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.62)
        ]
        let brightAttrs: [NSAttributedString.Key: Any] = [
            .font: curFont,
            .foregroundColor: highlightColor
        ]
        let nextAttrs: [NSAttributedString.Key: Any] = [
            .font: nextFont,
            .foregroundColor: NSColor.white.withAlphaComponent(0.82)
        ]
        let sepAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(12.0, currentFontSize - 3.0), weight: .bold),
            .foregroundColor: highlightColor2.withAlphaComponent(0.92)
        ]

        let curStr = currentLineText as NSString
        let curSize = curStr.size(withAttributes: baseAttrs)
        let hasNext = !nextLineText.isEmpty

        let maxCurW: CGFloat = hasNext ? min(curSize.width + 6, availW * 0.62) : availW
        let curY = (bounds.height - curSize.height) / 2.0 + 1.0

        var scrollOffset: CGFloat = 0
        if curSize.width > maxCurW {
            let overflow = curSize.width - maxCurW + 8
            scrollOffset = max(0, min(overflow, overflow * max(0, (lineProgress - 0.25) / 0.65)))
        }

        let curClipRect = CGRect(x: leftStart, y: 2, width: maxCurW, height: bounds.height - 4)

        // 1. Draw un-sung base text of current line
        ctx.saveGState()
        ctx.clip(to: curClipRect)
        curStr.draw(at: NSPoint(x: leftStart - scrollOffset, y: curY), withAttributes: baseAttrs)
        ctx.restoreGState()

        // 2. Draw flowing karaoke-swept vibrant highlight over sung portion
        let sweptW = curSize.width * max(0.0, min(1.0, lineProgress))
        let visibleSweptW = max(0, min(maxCurW, sweptW - scrollOffset))
        if visibleSweptW > 0.5 {
            ctx.saveGState()
            ctx.clip(to: CGRect(x: leftStart, y: 2, width: visibleSweptW, height: bounds.height - 4))
            ctx.setShadow(offset: .zero, blur: 6.0, color: highlightColor.withAlphaComponent(0.75).cgColor)
            curStr.draw(at: NSPoint(x: leftStart - scrollOffset, y: curY), withAttributes: brightAttrs)
            ctx.restoreGState()
        }

        // 3. Draw upcoming next line on the right with subtle separator
        if hasNext {
            let sepStr = "  ▸  " as NSString
            let sepSize = sepStr.size(withAttributes: sepAttrs)
            let sepX = leftStart + maxCurW
            let sepY = (bounds.height - sepSize.height) / 2.0 + 1.0

            let nextX = sepX + sepSize.width
            let nextAvailW = bounds.width - rightPad - nextX
            if nextAvailW > 40 {
                sepStr.draw(at: NSPoint(x: sepX, y: sepY), withAttributes: sepAttrs)

                let nextStr = nextLineText as NSString
                let nextSize = nextStr.size(withAttributes: nextAttrs)
                let nextY = (bounds.height - nextSize.height) / 2.0 + 1.0

                ctx.saveGState()
                ctx.clip(to: CGRect(x: nextX, y: 2, width: nextAvailW, height: bounds.height - 4))
                let para = NSMutableParagraphStyle()
                para.lineBreakMode = .byTruncatingTail
                var nAttrs = nextAttrs
                nAttrs[.paragraphStyle] = para
                nextStr.draw(in: NSRect(x: nextX, y: nextY, width: nextAvailW, height: nextSize.height + 2), withAttributes: nAttrs)
                ctx.restoreGState()
            }
        }
    }
}

// MARK: - Color Themes

enum LyricsTheme: String, CaseIterable {
    case artwork = "artwork"   // 随封面
    case aurora  = "aurora"    // 极光
    case sunset  = "sunset"    // 日落
    case sakura  = "sakura"    // 樱粉

    var highlight: NSColor {
        switch self {
        case .artwork: return NSColor(calibratedRed: 0.25, green: 1.0, blue: 0.92, alpha: 1.0)
        case .aurora:  return NSColor(calibratedRed: 0.30, green: 0.98, blue: 1.00, alpha: 1.0)
        case .sunset:  return NSColor(calibratedRed: 1.00, green: 0.88, blue: 0.32, alpha: 1.0)
        case .sakura:  return NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.90, alpha: 1.0)
        }
    }

    var separator: NSColor {
        switch self {
        case .artwork: return NSColor(calibratedRed: 1.00, green: 0.88, blue: 0.35, alpha: 1.0)
        case .aurora:  return NSColor(calibratedRed: 0.75, green: 0.62, blue: 1.00, alpha: 1.0)
        case .sunset:  return NSColor(calibratedRed: 1.00, green: 0.56, blue: 0.40, alpha: 1.0)
        case .sakura:  return NSColor(calibratedRed: 1.00, green: 0.86, blue: 0.55, alpha: 1.0)
        }
    }

    var bgColors: [CGColor]? {
        switch self {
        case .artwork: return nil
        case .aurora:
            return [
                NSColor(calibratedRed: 0.04, green: 0.24, blue: 0.42, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.22, green: 0.12, blue: 0.52, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.04, green: 0.34, blue: 0.38, alpha: 1.0).cgColor
            ]
        case .sunset:
            return [
                NSColor(calibratedRed: 0.48, green: 0.14, blue: 0.12, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.52, green: 0.14, blue: 0.34, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.36, green: 0.16, blue: 0.06, alpha: 1.0).cgColor
            ]
        case .sakura:
            return [
                NSColor(calibratedRed: 0.48, green: 0.14, blue: 0.34, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.34, green: 0.14, blue: 0.48, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.52, green: 0.22, blue: 0.38, alpha: 1.0).cgColor
            ]
        }
    }

    var progressColors: [CGColor] {
        switch self {
        case .artwork:
            return [
                NSColor(calibratedRed: 0.15, green: 0.95, blue: 0.92, alpha: 0.95).cgColor,
                NSColor(calibratedRed: 1.00, green: 0.45, blue: 0.82, alpha: 0.95).cgColor,
                NSColor(calibratedRed: 1.00, green: 0.88, blue: 0.30, alpha: 1.00).cgColor
            ]
        case .aurora:
            return [
                NSColor(calibratedRed: 0.10, green: 0.96, blue: 0.95, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.45, green: 0.65, blue: 1.00, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.82, green: 0.42, blue: 1.00, alpha: 1.0).cgColor
            ]
        case .sunset:
            return [
                NSColor(calibratedRed: 1.00, green: 0.42, blue: 0.25, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.22, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 1.00, green: 0.35, blue: 0.65, alpha: 1.0).cgColor
            ]
        case .sakura:
            return [
                NSColor(calibratedRed: 1.00, green: 0.52, blue: 0.78, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.96, green: 0.76, blue: 1.00, alpha: 1.0).cgColor,
                NSColor(calibratedRed: 0.72, green: 0.56, blue: 1.00, alpha: 1.0).cgColor
            ]
        }
    }
}

// MARK: - Rich Animated Karaoke Touch Bar View

final class KaraokeTouchBarView: NSView {
    private let bgGradient = CAGradientLayer()
    private let progressGlow = CAGradientLayer()

    private let artworkView = NSImageView()
    private let eqStack = NSView()
    private var eqBars: [CALayer] = []
    private let lyricCanvas = LyricCanvasView()

    var currentFontSize: CGFloat {
        get { lyricCanvas.currentFontSize }
        set { lyricCanvas.currentFontSize = newValue }
    }
    var currentLineText: String {
        get { lyricCanvas.currentLineText }
        set { lyricCanvas.currentLineText = newValue }
    }
    var nextLineText: String {
        get { lyricCanvas.nextLineText }
        set { lyricCanvas.nextLineText = newValue }
    }
    var lineProgress: CGFloat {
        get { lyricCanvas.lineProgress }
        set { lyricCanvas.lineProgress = newValue }
    }
    var isPlaying: Bool = false {
        didSet {
            if oldValue != isPlaying {
                updateEQAnimation()
            }
        }
    }

    private var accentColor1 = NSColor(calibratedHue: 0.56, saturation: 0.85, brightness: 0.38, alpha: 1.0)
    private var accentColor2 = NSColor(calibratedHue: 0.80, saturation: 0.82, brightness: 0.46, alpha: 1.0)
    private var currentTheme: LyricsTheme = .artwork
    private var phase: CGFloat = 0.0

    func applyTheme(_ theme: LyricsTheme) {
        currentTheme = theme
        lyricCanvas.highlightColor = theme.highlight
        lyricCanvas.highlightColor2 = theme.separator
        lyricCanvas.needsDisplay = true
        progressGlow.colors = theme.progressColors
        updateGradientColors()
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.masksToBounds = true

        // Flowing vibrant gradient background (bottom layer)
        bgGradient.zPosition = -10
        bgGradient.startPoint = CGPoint(x: 0, y: 0.5)
        bgGradient.endPoint = CGPoint(x: 1, y: 0.5)
        bgGradient.colors = [
            accentColor1.cgColor,
            accentColor2.cgColor,
            NSColor(calibratedHue: 0.68, saturation: 0.80, brightness: 0.28, alpha: 1.0).cgColor
        ]
        layer?.addSublayer(bgGradient)

        // Bottom flowing progress light bar
        progressGlow.zPosition = 5
        progressGlow.startPoint = CGPoint(x: 0, y: 0.5)
        progressGlow.endPoint = CGPoint(x: 1, y: 0.5)
        progressGlow.colors = [
            NSColor(calibratedRed: 0.15, green: 0.95, blue: 0.92, alpha: 0.95).cgColor,
            NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.82, alpha: 0.95).cgColor,
            NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.30, alpha: 1.0).cgColor
        ]
        progressGlow.cornerRadius = 1.2
        layer?.addSublayer(progressGlow)

        // Rounded album artwork
        artworkView.wantsLayer = true
        artworkView.imageScaling = .scaleProportionallyUpOrDown
        artworkView.layer?.cornerRadius = 5
        artworkView.layer?.masksToBounds = true
        artworkView.layer?.borderWidth = 1.0
        artworkView.layer?.borderColor = NSColor.white.withAlphaComponent(0.38).cgColor
        artworkView.layer?.zPosition = 10
        artworkView.image = makeDefaultArt()
        addSubview(artworkView)

        // Animated mini equalizer bars next to artwork
        eqStack.wantsLayer = true
        eqStack.layer?.zPosition = 10
        addSubview(eqStack)
        let barColors: [NSColor] = [
            NSColor(calibratedRed: 0.25, green: 0.98, blue: 0.88, alpha: 1.0),
            NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.30, alpha: 1.0),
            NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.78, alpha: 1.0)
        ]
        for i in 0..<3 {
            let bar = CALayer()
            bar.backgroundColor = barColors[i].cgColor
            bar.cornerRadius = 1.2
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.0)
            bar.frame = CGRect(x: CGFloat(i) * 5.0, y: 4, width: 3.0, height: 6)
            eqStack.layer?.addSublayer(bar)
            eqBars.append(bar)
        }

        // Foreground lyric canvas (top layer)
        lyricCanvas.wantsLayer = true
        lyricCanvas.layer?.zPosition = 20
        addSubview(lyricCanvas)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func makeDefaultArt() -> NSImage {
        let img = NSImage(size: NSSize(width: 26, height: 26))
        img.lockFocus()
        let grad = NSGradient(starting: NSColor(calibratedRed: 0.18, green: 0.82, blue: 0.95, alpha: 1),
                              ending: NSColor(calibratedRed: 0.86, green: 0.28, blue: 0.78, alpha: 1))
        grad?.draw(in: NSRect(x: 0, y: 0, width: 26, height: 26), angle: 45)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let s = "♪" as NSString
        let sz = s.size(withAttributes: attrs)
        s.draw(at: NSPoint(x: (26 - sz.width) / 2, y: (26 - sz.height) / 2), withAttributes: attrs)
        img.unlockFocus()
        return img
    }

    func updateArtwork(_ image: NSImage?) {
        if let img = image {
            artworkView.image = img
            let (c1, c2) = extractVibrantColors(from: img)
            accentColor1 = c1
            accentColor2 = c2
        } else {
            artworkView.image = makeDefaultArt()
            accentColor1 = NSColor(calibratedHue: 0.56, saturation: 0.85, brightness: 0.38, alpha: 1.0)
            accentColor2 = NSColor(calibratedHue: 0.80, saturation: 0.82, brightness: 0.46, alpha: 1.0)
        }
        updateGradientColors()
    }

    func tickAnimation() {
        if isPlaying {
            phase += 0.035
            let shift = 0.5 + 0.35 * sin(phase)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bgGradient.locations = [0.0, NSNumber(value: Double(shift)), 1.0]
            let barW = max(0, min(bounds.width, bounds.width * lineProgress))
            progressGlow.frame = CGRect(x: 0, y: 0, width: barW, height: 2.4)
            CATransaction.commit()
        }
    }

    private func updateGradientColors() {
        if let fixed = currentTheme.bgColors {
            bgGradient.colors = fixed
        } else {
            let darkEdge = accentColor1.blended(withFraction: 0.45, of: .black) ?? accentColor1
            bgGradient.colors = [accentColor1.cgColor, accentColor2.cgColor, darkEdge.cgColor]
        }
    }

    private func updateEQAnimation() {
        for (i, bar) in eqBars.enumerated() {
            bar.removeAllAnimations()
            if isPlaying {
                let anim = CABasicAnimation(keyPath: "bounds.size.height")
                anim.fromValue = [5.0, 9.0, 6.0][i]
                anim.toValue = [17.0, 19.0, 15.0][i]
                anim.duration = [0.38, 0.29, 0.44][i]
                anim.autoreverses = true
                anim.repeatCount = .infinity
                anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                bar.add(anim, forKey: "eq")
            } else {
                bar.bounds.size.height = 5.0
            }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgGradient.frame = bounds
        let barW = max(0, min(bounds.width, bounds.width * lineProgress))
        progressGlow.frame = CGRect(x: 0, y: 0, width: barW, height: 2.4)
        CATransaction.commit()

        artworkView.frame = NSRect(x: 6, y: 2, width: 26, height: 26)
        eqStack.frame = NSRect(x: 38, y: 3, width: 16, height: 24)
        lyricCanvas.frame = bounds
    }
}

// MARK: - Now Playing Track State

struct TrackState {
    var bundleId: String = ""
    var appName: String = ""
    var title: String = ""
    var artist: String = ""
    var isPlaying: Bool = false
    var elapsed: TimeInterval = 0
    var timestamp: TimeInterval = 0
    var duration: TimeInterval = 0

    func currentPosition(offset: TimeInterval) -> TimeInterval {
        if isPlaying && timestamp > 0 {
            let now = Date().timeIntervalSince1970
            return max(0, elapsed + (now - timestamp) + offset)
        }
        return max(0, elapsed + offset)
    }
}

// MARK: - Native Soda Music Live Lyric Reader (via macOS Accessibility API)

struct NativeLyricSnapshot {
    let currentLine: String
    let nextLine: String
    let lineIndex: Int
}

final class SodaNativeLyricReader {
    private let queue = DispatchQueue(label: "soda.ax.reader", qos: .userInitiated)
    private var cachedLyricsView: AXUIElement?
    private var cachedPid: pid_t = 0
    private var lastSearchTime: Date = .distantPast

    static func isTrusted(prompt: Bool = false) -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(opts)
    }

    private func attr(_ el: AXUIElement, _ name: String) -> Any? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success ? v : nil
    }

    private func findLyricsView(_ el: AXUIElement, depth: Int = 0) -> AXUIElement? {
        if depth > 28 { return nil }
        let cls = (attr(el, "AXDOMClassList") as? [String])?.joined(separator: ",") ?? ""
        if cls.contains("lyrics-view") { return el }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            for c in children {
                if let found = findLyricsView(c, depth: depth + 1) { return found }
            }
        }
        return nil
    }

    private func firstStaticText(_ el: AXUIElement, depth: Int = 0) -> String {
        if depth > 6 { return "" }
        let role = (attr(el, kAXRoleAttribute) as? String) ?? ""
        if role == "AXStaticText" {
            let val = (attr(el, kAXValueAttribute) as? String) ?? ""
            let title = (attr(el, kAXTitleAttribute) as? String) ?? ""
            let txt = (!val.isEmpty ? val : title).trimmingCharacters(in: .whitespacesAndNewlines)
            if !txt.isEmpty { return txt }
        }
        if let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] {
            var parts: [String] = []
            for c in children {
                let s = firstStaticText(c, depth: depth + 1)
                if !s.isEmpty { parts.append(s) }
            }
            return parts.joined(separator: " ")
        }
        return ""
    }

    private func collectLineRows(_ el: AXUIElement, depth: Int = 0) -> [(cls: String, text: String, y: CGFloat)] {
        if depth > 6 { return [] }
        guard let children = attr(el, kAXChildrenAttribute) as? [AXUIElement] else { return [] }
        // If children look like a list of lyric rows (>= 4 items with text)
        var rows: [(cls: String, text: String, y: CGFloat)] = []
        for c in children {
            let txt = firstStaticText(c)
            if !txt.isEmpty {
                let cls = ((attr(c, "AXDOMClassList") as? [String]) ?? []).sorted().joined(separator: "|")
                var y: CGFloat = 0
                if let posVal = attr(c, kAXPositionAttribute) {
                    var pt = CGPoint.zero
                    if AXValueGetValue(posVal as! AXValue, .cgPoint, &pt) { y = pt.y }
                }
                rows.append((cls, txt, y))
            }
        }
        if rows.count >= 4 {
            return rows
        }
        for c in children {
            let sub = collectLineRows(c, depth: depth + 1)
            if sub.count >= 4 { return sub }
        }
        return rows
    }

    func poll(completion: @escaping (NativeLyricSnapshot?) -> Void) {
        queue.async {
            guard Self.isTrusted(prompt: false),
                  let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.soda.music").first else {
                self.cachedLyricsView = nil
                completion(nil)
                return
            }

            let pid = app.processIdentifier
            if pid != self.cachedPid {
                self.cachedPid = pid
                self.cachedLyricsView = nil
                let axApp = AXUIElementCreateApplication(pid)
                AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            }

            var lv = self.cachedLyricsView
            if lv != nil {
                // Verify cached element is still valid
                if self.attr(lv!, kAXRoleAttribute) == nil {
                    lv = nil
                    self.cachedLyricsView = nil
                }
            }

            if lv == nil {
                let now = Date()
                if now.timeIntervalSince(self.lastSearchTime) < 1.5 {
                    completion(nil)
                    return
                }
                self.lastSearchTime = now
                let axApp = AXUIElementCreateApplication(pid)
                AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
                if let wins = self.attr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
                    for w in wins {
                        if let found = self.findLyricsView(w) {
                            lv = found
                            self.cachedLyricsView = found
                            break
                        }
                    }
                }
            }

            guard let lyricsView = lv else {
                completion(nil)
                return
            }

            let rows = self.collectLineRows(lyricsView)
            guard !rows.isEmpty else {
                completion(nil)
                return
            }

            // Detect active line:
            // Method 1: explicit keyword in class name (active/current/playing/highlight)
            var activeIdx: Int? = rows.firstIndex { r in
                let l = r.cls.lowercased()
                return l.contains("active") || l.contains("current") || l.contains("playing") || l.contains("highlight")
            }

            // Method 2: minority class outlier (e.g. 1 active row vs N inactive rows)
            if activeIdx == nil {
                var freq: [String: Int] = [:]
                for r in rows { freq[r.cls, default: 0] += 1 }
                if freq.count >= 2 {
                    let minority = freq.filter { $0.value == 1 }.keys
                    if let m = minority.first {
                        activeIdx = rows.firstIndex { $0.cls == m }
                    }
                }
            }

            // Method 3: row closest to upper-middle focal band of lyrics-view
            if activeIdx == nil {
                var viewY: CGFloat = 0
                var viewH: CGFloat = 400
                if let pVal = self.attr(lyricsView, kAXPositionAttribute) {
                    var pt = CGPoint.zero
                    if AXValueGetValue(pVal as! AXValue, .cgPoint, &pt) { viewY = pt.y }
                }
                if let sVal = self.attr(lyricsView, kAXSizeAttribute) {
                    var sz = CGSize.zero
                    if AXValueGetValue(sVal as! AXValue, .cgSize, &sz) { viewH = sz.height }
                }
                let targetY = viewY + viewH * 0.30
                activeIdx = rows.enumerated().min(by: { abs($0.element.y - targetY) < abs($1.element.y - targetY) })?.offset
            }

            guard let idx = activeIdx else {
                completion(nil)
                return
            }
            let curText = rows[idx].text
            let nextText = (idx + 1 < rows.count) ? rows[idx + 1].text : ""
            completion(NativeLyricSnapshot(currentLine: curText, nextLine: nextText, lineIndex: idx))
        }
    }
}

// MARK: - App Delegate

extension NSTouchBarItem.Identifier {
    static let trayItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.tray")
    static let escItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.esc")
    static let volDownItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.voldown")
    static let volUpItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.volup")
    static let prevItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.prev")
    static let playItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.play")
    static let nextItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.next")
    static let lyricsItem = NSTouchBarItem.Identifier("com.qingsong.touchbarlyrics.lyrics")
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSTouchBarDelegate {
    private var modalTouchBar: NSTouchBar!
    private var trayTouchBarItem: NSCustomTouchBarItem!
    private var karaokeView: KaraokeTouchBarView!
    private var nativePlayButton: NSButton?

    private var adapterProcess: Process?
    private var serveProcess: Process?
    private var serveStdin: FileHandle?
    private var track = TrackState()
    private var candidates: [LyricCandidate] = []
    private var candidateIndex: Int = 0
    private var loadedLocalPath: String = ""
    private var loadedLocalMtime: Date = .distantPast
    private var localCheckCounter: Int = 0
    private var axPollCounter: Int = 0
    private var axPollInFlight: Bool = false
    private var statusDumpCounter: Int = 0
    private let fetcher = LyricFetcher()
    private let sodaReader = SodaNativeLyricReader()
    private var usingNativeSoda: Bool = false
    private var nativeLineStart: Date = Date()
    private var nativeLastLine: String = ""
    private var nativeEstSpan: TimeInterval = 3.6
    private var timer: Timer?

    private var fontSize: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: "FontSize")
            return v > 0 ? CGFloat(v) : 18.0
        }
        set {
            UserDefaults.standard.set(Double(newValue), forKey: "FontSize")
            karaokeView?.currentFontSize = newValue
        }
    }

    private var theme: LyricsTheme {
        get {
            let raw = UserDefaults.standard.string(forKey: "LyricsTheme") ?? "artwork"
            return LyricsTheme(rawValue: raw) ?? .artwork
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "LyricsTheme")
            karaokeView?.applyTheme(newValue)
        }
    }

    private var timeOffset: TimeInterval = 0.0

    private var currentLyrics: [LyricLine] {
        guard !candidates.isEmpty, candidateIndex < candidates.count else { return [] }
        return candidates[candidateIndex].lines
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupTouchBar()
        setupPortalObservers()
        startMediaRemoteAdapter()
        startMediaRemoteServe()
        startTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            self.presentTouchBar()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        adapterProcess?.terminate()
        serveProcess?.terminate()
    }

    // MARK: Portal Integration (Controlled from Mac 性能监测)

    private func setupPortalObservers() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handlePortalPresent), name: Notification.Name("com.qingsong.touchbarlyrics.present"), object: nil)
        dnc.addObserver(self, selector: #selector(handlePortalFontSize(_:)), name: Notification.Name("com.qingsong.touchbarlyrics.fontsize"), object: nil)
        dnc.addObserver(self, selector: #selector(handlePortalTheme(_:)), name: Notification.Name("com.qingsong.touchbarlyrics.theme"), object: nil)
    }

    @objc private func handlePortalPresent() {
        DispatchQueue.main.async { self.presentTouchBar() }
    }

    @objc private func handlePortalFontSize(_ note: Notification) {
        if let str = note.object as? String, let v = Double(str), v >= 12, v <= 26 {
            DispatchQueue.main.async { self.fontSize = CGFloat(v) }
        }
    }

    @objc private func handlePortalTheme(_ note: Notification) {
        if let str = note.object as? String, let t = LyricsTheme(rawValue: str) {
            DispatchQueue.main.async { self.theme = t }
        }
    }

    private func rebuildMenu() {
        // Headless: managed cleanly via Mac 性能监测 portal
    }

    // MARK: Touch Bar

    private func setupTouchBar() {
        // Native Touch Bar items: Home + vol- + vol+ + prev + play/pause + next (~1/3) + lyrics (~2/3)
        DFRSystemModalShowsCloseBoxWhenFrontMost(false)

        trayTouchBarItem = NSCustomTouchBarItem(identifier: .trayItem)
        let trayBtn = NSButton(title: "♪", target: self, action: #selector(presentTouchBar))
        trayBtn.font = NSFont.systemFont(ofSize: 16, weight: .bold)
        trayTouchBarItem.view = trayBtn
        NSTouchBarItem.addSystemTrayItem(trayTouchBarItem)
        DFRElementSetControlStripPresenceForIdentifier(.trayItem, true)

        karaokeView = KaraokeTouchBarView(frame: NSRect(x: 0, y: 0, width: 660, height: 30))
        karaokeView.translatesAutoresizingMaskIntoConstraints = false
        karaokeView.currentFontSize = fontSize
        karaokeView.applyTheme(theme)

        modalTouchBar = NSTouchBar()
        modalTouchBar.delegate = self
        modalTouchBar.defaultItemIdentifiers = [
            .escItem, .volDownItem, .volUpItem,
            .prevItem, .playItem, .nextItem,
            .lyricsItem
        ]
    }

    @objc private func presentTouchBar() {
        NSTouchBar.presentSystemModalTouchBar(modalTouchBar, placement: 1, systemTrayItemIdentifier: .trayItem)
    }

    @objc private func tbHome() { NSTouchBar.dismissSystemModalTouchBar(modalTouchBar) }
    @objc private func tbVolDown() { adjustSystemVolume(delta: -6) }
    @objc private func tbVolUp() { adjustSystemVolume(delta: 6) }
    @objc private func tbPrev() { sendServeCommand("previous_track") }
    @objc private func tbPlayPause() { sendServeCommand("toggle_play_pause") }
    @objc private func tbNext() { sendServeCommand("next_track") }

    private func startMediaRemoteServe() {
        let bundle = Bundle.main
        let scriptPath = bundle.resourcePath! + "/run.pl"
        let dylibPath = bundle.privateFrameworksPath! + "/MediaRemoteAdapter.framework/MediaRemoteAdapter"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [scriptPath, dylibPath, "serve"]
        let inPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            self.serveProcess = proc
            self.serveStdin = inPipe.fileHandleForWriting
        } catch {}
    }

    private func sendServeCommand(_ cmd: String) {
        if serveProcess == nil || !(serveProcess?.isRunning ?? false) {
            startMediaRemoteServe()
        }
        if let data = "\(cmd)\n".data(using: .utf8) {
            try? serveStdin?.write(contentsOf: data)
        }
    }

    private func makeNativeButtonItem(identifier: NSTouchBarItem.Identifier, image: NSImage?, title: String? = nil, width: CGFloat, action: Selector) -> NSCustomTouchBarItem {
        let item = NSCustomTouchBarItem(identifier: identifier)
        let btn: NSButton
        if let img = image {
            btn = NSButton(image: img, target: self, action: action)
        } else {
            btn = NSButton(title: title ?? "", target: self, action: action)
        }
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: width)
        ])
        item.view = btn
        return item
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        switch identifier {
        case .escItem:
            let homeImg = NSImage(systemSymbolName: "house.fill", accessibilityDescription: "默认触控栏")
                ?? NSImage(named: NSImage.homeTemplateName)
            return makeNativeButtonItem(identifier: identifier, image: homeImg, title: "Home", width: 48, action: #selector(tbHome))
        case .volDownItem:
            return makeNativeButtonItem(identifier: identifier, image: NSImage(named: NSImage.touchBarVolumeDownTemplateName), width: 46, action: #selector(tbVolDown))
        case .volUpItem:
            return makeNativeButtonItem(identifier: identifier, image: NSImage(named: NSImage.touchBarVolumeUpTemplateName), width: 46, action: #selector(tbVolUp))
        case .prevItem:
            return makeNativeButtonItem(identifier: identifier, image: NSImage(named: NSImage.touchBarRewindTemplateName), width: 46, action: #selector(tbPrev))
        case .playItem:
            let img = NSImage(named: track.isPlaying ? NSImage.touchBarPauseTemplateName : NSImage.touchBarPlayTemplateName)
            let item = makeNativeButtonItem(identifier: identifier, image: img, width: 50, action: #selector(tbPlayPause))
            self.nativePlayButton = item.view as? NSButton
            return item
        case .nextItem:
            return makeNativeButtonItem(identifier: identifier, image: NSImage(named: NSImage.touchBarFastForwardTemplateName), width: 46, action: #selector(tbNext))
        case .lyricsItem:
            let item = NSCustomTouchBarItem(identifier: identifier)
            NSLayoutConstraint.activate([
                karaokeView.widthAnchor.constraint(greaterThanOrEqualToConstant: 640),
                karaokeView.heightAnchor.constraint(equalToConstant: 30)
            ])
            item.view = karaokeView
            return item
        default:
            return nil
        }
    }

    // MARK: MediaRemoteAdapter

    private func startMediaRemoteAdapter() {
        let bundle = Bundle.main
        let scriptPath = bundle.resourcePath! + "/run.pl"
        let dylibPath = bundle.privateFrameworksPath! + "/MediaRemoteAdapter.framework/MediaRemoteAdapter"

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        proc.arguments = [scriptPath, dylibPath, "loop"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        var buffer = Data()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] fh in
            let chunk = fh.availableData
            if chunk.isEmpty { return }
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: 0..<nl)
                buffer.removeSubrange(0...nl)
                self?.handleAdapterLine(lineData)
            }
        }
        do {
            try proc.run()
            self.adapterProcess = proc
        } catch {
            DispatchQueue.main.async {
                self.karaokeView.currentLineText = "媒体监听启动失败"
            }
        }
    }

    private func handleAdapterLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return }

        DispatchQueue.main.async {
            let newBundle = (payload["bundleIdentifier"] as? String) ?? self.track.bundleId
            let newAppName = (payload["applicationName"] as? String) ?? self.track.appName
            let newTitle = (payload["title"] as? String) ?? self.track.title
            let newArtist = (payload["artist"] as? String) ?? self.track.artist
            let appChanged = !newBundle.isEmpty && newBundle != self.track.bundleId
            let changed = (newTitle != self.track.title || newArtist != self.track.artist || appChanged) && !newTitle.isEmpty

            self.track.bundleId = newBundle
            self.track.appName = newAppName
            self.track.title = newTitle
            self.track.artist = newArtist
            if let playing = payload["isPlaying"] as? Bool {
                self.track.isPlaying = playing
                self.karaokeView.isPlaying = playing
                let imgName = playing ? NSImage.touchBarPauseTemplateName : NSImage.touchBarPlayTemplateName
                self.nativePlayButton?.image = NSImage(named: imgName)
            }
            if let elapsedUs = payload["elapsedTimeMicros"] as? Double {
                self.track.elapsed = elapsedUs / 1_000_000.0
            }
            if let tsUs = payload["timestampEpochMicros"] as? Double {
                self.track.timestamp = tsUs / 1_000_000.0
            }
            if let durUs = payload["durationMicros"] as? Double {
                self.track.duration = durUs / 1_000_000.0
            }
            if let b64 = payload["artworkDataBase64"] as? String,
               let imgData = Data(base64Encoded: b64),
               let img = NSImage(data: imgData) {
                self.karaokeView.updateArtwork(img)
            }

            if changed {
                self.candidates = []
                self.candidateIndex = 0
                self.loadedLocalPath = ""
                self.loadedLocalMtime = .distantPast
                self.timeOffset = 0
                if newBundle != "com.soda.music" {
                    self.usingNativeSoda = false
                    self.nativeLastLine = ""
                }
                self.karaokeView.currentLineText = newTitle
                self.karaokeView.nextLineText = newArtist
                self.karaokeView.lineProgress = 0.0
                self.rebuildMenu()

                // Fetch own-platform lyrics (for Soda Music, native AX reader takes priority when window is open)
                self.fetcher.fetch(title: newTitle, artist: newArtist, duration: self.track.duration, bundleId: newBundle) { [weak self] list in
                    guard let self = self, self.track.title == newTitle, self.track.bundleId == newBundle else { return }
                    self.candidates = list
                    self.candidateIndex = 0
                    self.rebuildMenu()
                    if !self.usingNativeSoda {
                        if list.isEmpty {
                            self.karaokeView.currentLineText = "♪ \(newTitle)"
                            self.karaokeView.nextLineText = newArtist
                            self.karaokeView.lineProgress = 1.0
                        } else {
                            self.updateCurrentLyric()
                        }
                    }
                }
            }
        }
    }

    private func startTimer() {
        // 30fps smooth karaoke sweep & flowing gradient background
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.karaokeView.tickAnimation()

            // Fast 66ms native Soda Music lyric polling (every 2 frames @ 30fps)
            self.axPollCounter += 1
            if self.axPollCounter >= 2 {
                self.axPollCounter = 0
                self.pollNativeSodaLyrics()
            }

            if self.usingNativeSoda {
                if self.track.isPlaying {
                    let elapsed = Date().timeIntervalSince(self.nativeLineStart)
                    let p = CGFloat(max(0.0, min(1.0, elapsed / max(1.2, self.nativeEstSpan))))
                    self.karaokeView.lineProgress = p
                }
            } else {
                self.updateCurrentLyric()
            }

            self.statusDumpCounter += 1
            if self.statusDumpCounter >= 30 {
                self.statusDumpCounter = 0
                self.writeDebugStatus()
            }
        }
    }

    private func writeDebugStatus() {
        let src: String
        if usingNativeSoda {
            src = "汽水音乐原版直连"
        } else if !candidates.isEmpty && candidateIndex < candidates.count {
            let c = candidates[candidateIndex]
            src = "\(c.source): \(c.title) - \(c.artist)"
        } else {
            src = "无匹配歌词"
        }
        let info: [String: Any] = [
            "axTrusted": SodaNativeLyricReader.isTrusted(prompt: false),
            "bundleId": track.bundleId,
            "appName": track.appName,
            "title": track.title,
            "artist": track.artist,
            "isPlaying": track.isPlaying,
            "positionSec": round(track.currentPosition(offset: timeOffset) * 10) / 10,
            "usingNativeSoda": usingNativeSoda,
            "source": src,
            "candidateCount": candidates.count,
            "currentLine": karaokeView.currentLineText,
            "nextLine": karaokeView.nextLineText
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted]) {
            try? data.write(to: URL(fileURLWithPath: "/tmp/touchbar_lyrics_status.json"))
        }
    }

    private func pollNativeSodaLyrics() {
        // ONLY read Soda Music window when Soda Music is the active player!
        guard track.bundleId == "com.soda.music" else {
            if usingNativeSoda {
                usingNativeSoda = false
                nativeLastLine = ""
                rebuildMenu()
                updateCurrentLyric()
            }
            return
        }
        guard !axPollInFlight else { return }
        axPollInFlight = true
        sodaReader.poll { [weak self] snap in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.axPollInFlight = false
                guard self.track.bundleId == "com.soda.music" else { return }
                if let snap = snap {
                    let wasNative = self.usingNativeSoda
                    self.usingNativeSoda = true
                    if !wasNative { self.rebuildMenu() }
                    if snap.currentLine != self.nativeLastLine {
                        let now = Date()
                        let dt = now.timeIntervalSince(self.nativeLineStart)
                        if !self.nativeLastLine.isEmpty && dt > 1.0 && dt < 9.0 {
                            // Smooth adaptive estimate for next line sweep speed
                            self.nativeEstSpan = self.nativeEstSpan * 0.5 + dt * 0.5
                        }
                        self.nativeLastLine = snap.currentLine
                        self.nativeLineStart = now
                        self.karaokeView.currentLineText = snap.currentLine
                        self.karaokeView.nextLineText = snap.nextLine
                        self.karaokeView.lineProgress = 0.0
                    } else if self.karaokeView.nextLineText != snap.nextLine {
                        self.karaokeView.nextLineText = snap.nextLine
                    }
                } else {
                    if self.usingNativeSoda {
                        self.usingNativeSoda = false
                        self.rebuildMenu()
                        self.updateCurrentLyric()
                    }
                }
            }
        }
    }

    private func checkLocalLyricsHotReload() {
        guard !track.title.isEmpty else { return }
        if let local = fetcher.findLocalLyricsX(title: track.title, artist: track.artist) {
            if local.path != loadedLocalPath || local.mtime != loadedLocalMtime {
                loadedLocalPath = local.path
                loadedLocalMtime = local.mtime
                candidates = [local.candidate]
                candidateIndex = 0
                rebuildMenu()
                updateCurrentLyric()
            }
        }
    }

    private func updateCurrentLyric() {
        let lines = currentLyrics
        guard !lines.isEmpty else { return }
        let pos = track.currentPosition(offset: timeOffset)

        var idx = 0
        for i in 0..<lines.count {
            if lines[i].time <= pos + 0.14 {
                idx = i
            } else {
                break
            }
        }

        let cur = lines[idx]
        let nextText = (idx + 1 < lines.count) ? lines[idx + 1].text : ""
        let nextTime = (idx + 1 < lines.count) ? lines[idx + 1].time : max(track.duration, cur.time + 4.0)
        let span = max(0.6, nextTime - cur.time)
        let progress = CGFloat(max(0.0, min(1.0, (pos - cur.time) / span)))

        karaokeView.currentLineText = cur.text
        karaokeView.nextLineText = nextText
        karaokeView.lineProgress = progress
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
