// Krillion Hunter: a menu-bar app that reads Krillion prompts off your screen and
// floats answers at the top of the screen; number keys type them into the game.
//
// Daily dive / Unlimited ("Krillion" mode): ranks answers by how likely each is to be the
//   Krillion, using the game's own stated criteria (rare but gettable, fun, not "too clever").
// Puffer Party: watches the prompt panel, prepares a list of safe answers the moment a new
//   prompt appears, and skips any answer already shown on screen.
//
// ⌥⌘K  scan for a Krillion        ⇧⌥⌘K  set the daily prompt box
// ⌥⌘P  start/stop Puffer Party    ⇧⌥⌘P  set the party prompt box
// 1–9, 0  type that answer (while the bar is showing)     Esc  hide / stop party

import SwiftUI
import AppKit
import ScreenCaptureKit
import Vision
import Carbon.HIToolbox

// MARK: - Model

enum Mode: String, Codable { case daily, party }

struct Candidate: Identifiable, Hashable, Codable {
    var id = UUID()
    let answer: String
    let wiki: String?
    let familiarity: Int        // 1 (nobody knows it) ... 100 (everyone knows it)
    let fun: Int                // 1...10, how satisfying it is to land on
    let tooClever: Bool         // the stock "obscure" pick
    let confidence: Int         // 1...10, sure it's valid and in a standard list
    var pageviews: Int?         // last 30 days, English Wikipedia
    var score: Double           // ranking score, higher = pick first

    init(_ o: [String: Any]) {
        func int(_ k: String, _ d: Int) -> Int { (o[k] as? Int) ?? (o[k] as? Double).map { Int($0) } ?? d }
        answer = (o["a"] as? String) ?? ""
        wiki = (o["w"] as? String).flatMap { $0.isEmpty || $0 == "null" ? nil : $0 }
        familiarity = max(1, min(100, int("f", 50)))
        fun = max(1, min(10, int("fun", 5)))
        tooClever = (o["tc"] as? Bool) ?? false
        confidence = max(1, min(10, int("c", 8)))
        score = Double(100 - familiarity)
    }
}

enum HuntError: LocalizedError {
    case claudeNotFound, claudeFailed(String), timedOut, noText, screenPermission
    var errorDescription: String? {
        switch self {
        case .claudeNotFound: return "Couldn't find the `claude` command. Is Claude Code installed?"
        case .claudeFailed(let m): return "Claude Code failed: \(m)"
        case .timedOut: return "Claude Code took too long."
        case .noText: return "No text found in the prompt box. Press ⇧⌥⌘K (daily) or ⇧⌥⌘P (party) to redraw it."
        case .screenPermission:
            return "Krillion Hunter needs Screen Recording permission. Turn it on in System Settings → Privacy & Security → Screen & System Audio Recording, then quit and reopen the app."
        }
    }
}

// MARK: - Debug log (~/Library/Logs/KrillionHunter.log)

import ImageIO
import UniformTypeIdentifiers

enum DebugLog {
    /// Saves an image next to the log, e.g. exactly what the app captured from the prompt box.
    static func saveImage(_ img: CGImage, name: String) {
        let u = url.deletingLastPathComponent().appendingPathComponent(name)
        guard let dest = CGImageDestinationCreateWithURL(u as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/KrillionHunter.log")
    static func write(_ msg: String) {
        let line = "\(Date()) \(msg)\n"
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: url) }
    }
}

// MARK: - Settings & text helpers

enum Prefs {
    private static func key(_ m: Mode) -> String { m == .daily ? "region" : "region.party" }
    static func region(_ m: Mode) -> CGRect? {
        UserDefaults.standard.string(forKey: key(m)).map { NSRectFromString($0) }.flatMap { $0.isEmpty ? nil : $0 }
    }
    static func setRegion(_ r: CGRect, _ m: Mode) { UserDefaults.standard.set(NSStringFromRect(r), forKey: key(m)) }
    static var overlayOrigin: NSPoint? {
        get { UserDefaults.standard.string(forKey: "overlayOrigin").map { NSPointFromString($0) } }
        set { UserDefaults.standard.set(newValue.map { NSStringFromPoint($0) }, forKey: "overlayOrigin") }
    }
}

enum Text2 {
    static func tokens(_ s: String) -> [String] {
        s.lowercased().map { $0.isLetter || $0.isNumber ? $0 : " " }
            .reduce(into: "") { $0.append($1) }
            .split(separator: " ").map(String.init)
    }
    static let boilerplate: Set<String> = ["category", "any", "answer", "answers", "passes", "pass", "the",
                                           "puffer", "a", "an", "of", "name", "type", "your", "to", "for"]
    /// Words that identify the prompt itself (no game chrome, no category number).
    static func contentKey(_ s: String) -> Set<String> {
        Set(tokens(s).filter { !boilerplate.contains($0) && Int($0) == nil })
    }
    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        let u = a.union(b).count
        return u == 0 ? 1 : Double(a.intersection(b).count) / Double(u)
    }
    static func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isNewline).joined(separator: " ") }
}

// MARK: - Answer cache (repeat prompts are instant)

@MainActor
enum AnswerCache {
    struct Entry: Codable { let mode: Mode; let key: [String]; let prompt: String; let items: [Candidate] }

    private static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KrillionHunter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("answer-cache.json")
    }()
    private static var entries: [Entry] = (try? JSONDecoder().decode([Entry].self, from: Data(contentsOf: url))) ?? []

    static func lookup(_ text: String, _ mode: Mode) -> Entry? {
        let k = Text2.contentKey(text)
        guard k.count >= 2 else { return nil }
        return entries.last { $0.mode == mode && Text2.jaccard(Set($0.key), k) >= 0.8 }
    }

    static func store(_ text: String, _ mode: Mode, prompt: String, items: [Candidate]) {
        let k = Text2.contentKey(text)
        guard k.count >= 2, !items.isEmpty else { return }
        entries.removeAll { $0.mode == mode && Text2.jaccard(Set($0.key), k) >= 0.8 }
        entries.append(Entry(mode: mode, key: Array(k), prompt: prompt, items: items))
        if entries.count > 600 { entries.removeFirst(entries.count - 600) }
        try? JSONEncoder().encode(entries).write(to: url, options: .atomic)
    }

    static func clear() { entries = []; try? FileManager.default.removeItem(at: url) }
}

// MARK: - Claude Code (streaming)

final class ClaudeRun {
    let process = Process()
    func cancel() { if process.isRunning { process.terminate() } }
}

/// One answer request, possibly backed by a second identical one (see `ClaudeCode.hedgedStream`).
final class HedgedRun {
    var runs: [ClaudeRun] = []
    var winner: Int?
    var finished = Set<Int>()
    var hedgePending = false
    var hedged = false
    var cancelled = false
    func cancel() { cancelled = true; runs.forEach { $0.cancel() } }
}

enum ClaudeCode {
    static func locate() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude",
                          "/usr/local/bin/claude", "\(home)/.claude/local/claude"]
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return hit }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v claude"]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
        let s = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return s.isEmpty ? nil : s
    }

    static let systemPrompt = """
    You are an expert assistant for Krillion, a category-naming game. Every answer you give must \
    genuinely satisfy the prompt and be the kind of entry found in standard reference lists \
    (dictionaries, encyclopedias, Wikipedia lists). Output only JSON objects, one per line, nothing else.
    """

    private static func source(_ screenText: String?, _ typed: String?) -> String {
        if let t = screenText {
            return """
            Text read from the player's screen by OCR (may include game UI or OCR errors; \
            the game prompt is the category or question to answer):
            <<<
            \(t)
            >>>
            If there is no game prompt in that text, output only {"prompt": null}.
            """
        }
        return "Game prompt: \"\(typed ?? "")\""
    }

    static func dailyRequest(screenText: String?, typed: String?, count: Int) -> String {
        """
        \(source(screenText, typed))

        Goal: predict this prompt's "Krillion", the game's single hidden-gem answer. The game's creator says:
        - It is NOT chosen on rarity alone. Rarity is judged by how often the word or name turns up in what people read and write.
        - It is picked for "fun factor: the answer that's most satisfying to land on".
        - "The gem should be something at least a few of you actually get." So no ultra-deep cuts nobody would type.
        - It avoids "too clever" picks: "the go-to 'obscure' pick that isn't actually that obscure".
        - Answer sets are aggregated from datasets, so the Krillion is a standard, listable entry.
        Think: the answer a handful of players would type and then be delighted to discover was the gem.

        Line 1: {"prompt": "<the game prompt, cleaned up>"}
        Then up to \(count) valid answers, MOST LIKELY KRILLION FIRST, one per line:
        {"a": "<answer as a player would type it>", "w": "<exact English Wikipedia title or null>", "f": <familiarity 1-100: share of ordinary English speakers who could name it unprompted>, "fun": <1-10 how satisfying or delightful it is to land on>, "tc": <true if it's the stock 'obscure' answer trivia fans always reach for>, "c": <1-10 confidence it's valid and in a standard list>}
        Also include a few well-known answers with honest familiarity so rarity can be compared.
        """
    }

    static func partyRequest(screenText: String, count: Int) -> String {
        """
        \(source(screenText, nil))

        This is Puffer Party, a fast multiplayer round: the player must type a valid answer within seconds. \
        The screen may state a rule for what passes (e.g. "any answer passes the puffer"); follow it.

        Line 1: {"prompt": "<the game prompt, cleaned up>", "goal": "any" | "rare" | "common"}
        (goal comes from the stated rule; use "any" if there is none)
        Then up to \(count) valid answers, SAFEST FIRST: ones certain to be in a standard list and accepted. \
        If goal is "rare", put the rarest safe answers first; if "common", the most common first. One per line:
        {"a": "<short, easy to type>", "f": <familiarity 1-100>, "c": <1-10 confidence it's accepted>}
        No duplicates, no spelling variants of the same answer.
        """
    }

    /// Starts Claude Code and reports objects as they stream in. Callbacks run on the main queue.
    static func stream(_ input: String, model: String,
                       onPrompt: @escaping (_ prompt: String?, _ goal: String?) -> Void,
                       onItem: @escaping ([String: Any]) -> Void,
                       onFirstText: @escaping () -> Void,
                       onDone: @escaping (Error?) -> Void) -> ClaudeRun {
        let run = ClaudeRun()
        DispatchQueue.global(qos: .userInitiated).async {
            func finish(_ e: Error?) { DispatchQueue.main.async { onDone(e) } }
            guard let path = locate() else { finish(HuntError.claudeNotFound); return }

            let p = run.process
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = ["-p", input,
                           "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                           "--model", model, "--effort", "low",
                           "--tools", "", "--no-session-persistence",
                           "--system-prompt", systemPrompt]
            p.currentDirectoryURL = FileManager.default.temporaryDirectory
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "ANTHROPIC_API_KEY")          // use the subscription login
            env["MAX_THINKING_TOKENS"] = "0"                      // no thinking: much faster first answer
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
            p.environment = env
            let out = Pipe(), err = Pipe()
            p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch { finish(HuntError.claudeFailed(error.localizedDescription)); return }

            var errData = Data()
            let errGroup = DispatchGroup(); errGroup.enter()
            DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); errGroup.leave() }

            var timedOut = false
            let timer = DispatchWorkItem { if p.isRunning { timedOut = true; p.terminate() } }
            DispatchQueue.global().asyncAfter(wallDeadline: .now() + 120, execute: timer)   // wall clock: keeps counting across sleep

            var lineBuf = Data(), textBuf = "", resultError: String?, sawText = false
            func handle(_ obj: [String: Any]) {
                if obj.keys.contains("prompt") {
                    let pr = obj["prompt"] as? String, goal = obj["goal"] as? String
                    DispatchQueue.main.async { onPrompt(pr, goal) }
                } else if let a = obj["a"] as? String, !a.isEmpty {
                    DispatchQueue.main.async { onItem(obj) }
                }
            }
            let fh = out.fileHandleForReading
            while true {
                let d = fh.availableData
                if d.isEmpty { break }
                lineBuf.append(d)
                while let nl = lineBuf.firstIndex(of: 0x0A) {
                    let line = Data(lineBuf[lineBuf.startIndex..<nl])
                    lineBuf.removeSubrange(lineBuf.startIndex...nl)
                    guard let ev = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    switch ev["type"] as? String {
                    case "stream_event":
                        if let e = ev["event"] as? [String: Any], e["type"] as? String == "content_block_delta",
                           let delta = e["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                           let t = delta["text"] as? String {
                            if !sawText { sawText = true; DispatchQueue.main.async { onFirstText() } }
                            textBuf += t
                            for s in extractObjects(&textBuf) {
                                if let o = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] { handle(o) }
                            }
                        }
                    case "result":
                        if ev["is_error"] as? Bool == true { resultError = (ev["result"] as? String) ?? "unknown error" }
                    default: break
                    }
                }
            }
            p.waitUntilExit(); timer.cancel(); errGroup.wait()

            if timedOut { finish(HuntError.timedOut); return }
            if p.terminationReason == .uncaughtSignal { finish(nil); return }   // cancelled
            if let r = resultError { finish(HuntError.claudeFailed(String(r.prefix(300)))); return }
            if p.terminationStatus != 0 {
                let msg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                finish(HuntError.claudeFailed(msg.isEmpty ? "exit \(p.terminationStatus)" : String(msg.prefix(300)))); return
            }
            finish(nil)
        }
        return run
    }

    /// Like `stream`, but if no text has arrived after `hedgeAfter` seconds, starts an identical backup
    /// request (optionally on another model) and keeps whichever answers first. Haiku now and then
    /// stalls ~10s before its first token; Sonnet rarely does at the same moment.
    /// Callbacks run on the main queue.
    static func hedgedStream(_ input: String, model: String, backupModel: String? = nil, hedgeAfter: Double = 1.5,
                             onPrompt: @escaping (_ prompt: String?, _ goal: String?) -> Void,
                             onItem: @escaping ([String: Any]) -> Void,
                             onFirstText: @escaping () -> Void,
                             onDone: @escaping (Error?) -> Void) -> HedgedRun {
        let h = HedgedRun()
        func launch(_ idx: Int) {
            let r = stream(input, model: idx == 0 ? model : (backupModel ?? model),
                onPrompt: { p, g in if h.winner == idx { onPrompt(p, g) } },
                onItem: { o in if h.winner == idx { onItem(o) } },
                onFirstText: {
                    guard h.winner == nil, !h.cancelled else { return }
                    h.winner = idx
                    for (j, other) in h.runs.enumerated() where j != idx { other.cancel() }
                    onFirstText()
                },
                onDone: { e in
                    h.finished.insert(idx)
                    if h.winner == idx { onDone(e); return }
                    // Nobody produced text: report once every request has ended and no backup is pending.
                    if h.winner == nil, !h.cancelled, !h.hedgePending, h.finished.count == h.runs.count { onDone(e) }
                })
            h.runs.append(r)
        }
        launch(0)
        h.hedgePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + hedgeAfter) {
            h.hedgePending = false
            guard h.winner == nil, !h.cancelled else { return }
            h.hedged = true
            launch(1)
        }
        return h
    }

    /// Pulls every complete top-level {...} out of the buffer, leaving any partial object behind.
    static func extractObjects(_ buf: inout String) -> [String] {
        var out: [String] = []
        var depth = 0, inStr = false, esc = false
        var start: String.Index?
        var i = buf.startIndex
        while i < buf.endIndex {
            let c = buf[i]
            if inStr {
                if esc { esc = false } else if c == "\\" { esc = true } else if c == "\"" { inStr = false }
            } else if c == "\"" {
                if depth > 0 { inStr = true }
            } else if c == "{" {
                if depth == 0 { start = i }
                depth += 1
            } else if c == "}", depth > 0 {
                depth -= 1
                if depth == 0, let s = start { out.append(String(buf[s...i])); start = nil }
            }
            i = buf.index(after: i)
        }
        buf = (depth > 0 && start != nil) ? String(buf[start!...]) : ""
        return out
    }
}

// MARK: - Wikipedia page views

enum Wikipedia {
    static func pageviews(for titles: [String]) async -> [String: Int] {
        let unique = Array(Set(titles.filter { !$0.isEmpty }))
        let chunks = stride(from: 0, to: unique.count, by: 50).map { Array(unique[$0..<min($0 + 50, unique.count)]) }
        return await withTaskGroup(of: [String: Int].self) { group in
            for chunk in chunks { group.addTask { await fetch(chunk) } }
            var all: [String: Int] = [:]
            for await part in group { all.merge(part) { a, _ in a } }
            return all
        }
    }

    private static func fetch(_ chunk: [String]) async -> [String: Int] {
        var comps = URLComponents(string: "https://en.wikipedia.org/w/api.php")!
        comps.queryItems = [
            .init(name: "action", value: "query"), .init(name: "prop", value: "pageviews"),
            .init(name: "pvipdays", value: "30"), .init(name: "redirects", value: "1"),
            .init(name: "format", value: "json"), .init(name: "formatversion", value: "2"),
            .init(name: "titles", value: chunk.joined(separator: "|")),
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue("KrillionHunter/1.0 (personal desktop app)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 6
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let query = root["query"] as? [String: Any] else { return [:] }

        var finalOf: [String: String] = [:]
        for c in chunk { finalOf[c] = c }
        for key in ["normalized", "redirects"] {
            for m in (query[key] as? [[String: Any]]) ?? [] {
                if let from = m["from"] as? String, let to = m["to"] as? String {
                    for (orig, cur) in finalOf where cur == from { finalOf[orig] = to }
                }
            }
        }
        var views: [String: Int] = [:]
        for page in (query["pages"] as? [[String: Any]]) ?? [] {
            guard let title = page["title"] as? String, page["missing"] == nil,
                  let pv = page["pageviews"] as? [String: Any] else { continue }
            views[title] = pv.values.compactMap { $0 as? Int }.reduce(0, +)
        }
        var result: [String: Int] = [:]
        for (orig, final) in finalOf { if let v = views[final] { result[orig] = v } }
        return result
    }
}

// MARK: - Krillion scoring

enum Ranker {
    /// Rewards the "rare but gettable" sweet spot rather than raw rarity.
    static func band(_ f: Double) -> Double {
        switch f {
        case ..<2: return 0.35                          // so deep almost nobody types it
        case ..<8: return 0.5 + 0.5 * (f - 2) / 6
        case ...25: return 1.0                          // the sweet spot
        case ...50: return 1.0 - 0.7 * (f - 25) / 25
        default: return 0.15                            // everyone says it
        }
    }

    static func krillion(_ items: [Candidate]) -> [Candidate] {
        let views = items.compactMap { $0.pageviews }.sorted()
        func viewFamiliarity(_ v: Int) -> Double {       // percentile within this answer set, most viewed = 100
            guard views.count > 1 else { return 50 }
            return 100 * Double(views.filter { $0 < v }.count) / Double(views.count - 1)
        }
        let valid = items.filter { $0.confidence >= 5 }
        return (valid.isEmpty ? items : valid).enumerated().map { i, c in
            var c = c
            let fam = c.pageviews.map { 0.6 * Double(c.familiarity) + 0.4 * viewFamiliarity($0) } ?? Double(c.familiarity)
            let llmOrder = 1.0 - 0.15 * Double(i) / Double(max(items.count - 1, 1))   // small nudge for Claude's own order
            c.score = 100 * band(fam)
                * (0.55 + 0.045 * Double(c.fun))
                * (c.tooClever ? 0.5 : 1)
                * (c.confidence >= 7 ? 1 : 0.7)
                * llmOrder
            return c
        }
        .sorted { $0.score > $1.score }
    }
}

// MARK: - Screen reading

struct OCRLine { let text: String; let center: CGPoint }   // center in global Cocoa coordinates

enum ScreenReader {
    static func screen(for rect: CGRect) -> NSScreen? {
        NSScreen.screens.max {
            let a = $0.frame.intersection(rect), b = $1.frame.intersection(rect)
            return a.width * a.height < b.width * b.height
        }
    }

    /// Captures a rectangle given in global Cocoa coordinates.
    static func capture(_ rect: CGRect, maxScale: CGFloat = 4) async throws -> CGImage {
        guard let screen = screen(for: rect),
              let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            throw HuntError.noText
        }
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
        catch {
            DebugLog.write("SCShareableContent failed: \(error) preflight=\(CGPreflightScreenCaptureAccess())")
            if !CGPreflightScreenCaptureAccess() { throw HuntError.screenPermission }
            throw HuntError.claudeFailed("screen capture: \(error.localizedDescription)")
        }
        guard let display = content.displays.first(where: { $0.displayID == num.uint32Value }) else { throw HuntError.noText }
        let mine = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: mine, exceptingWindows: [])

        let r = rect.intersection(screen.frame)
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = CGRect(x: r.minX - screen.frame.minX, y: screen.frame.maxY - r.maxY,
                                width: r.width, height: r.height)
        let scale = min(screen.backingScaleFactor, maxScale)
        cfg.width = Int(r.width * scale); cfg.height = Int(r.height * scale)
        cfg.showsCursor = false
        do { return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg) }
        catch {
            DebugLog.write("captureImage failed: \(error) preflight=\(CGPreflightScreenCaptureAccess())")
            if !CGPreflightScreenCaptureAccess() { throw HuntError.screenPermission }
            throw HuntError.claudeFailed("screen capture: \(error.localizedDescription)")
        }
    }

    /// OCR off the main thread. `frame` is the capture rect, to report line positions on screen.
    static func lines(in image: CGImage, frame: CGRect, fast: Bool = false) async throws -> [OCRLine] {
        try await Task.detached(priority: .userInitiated) {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = fast ? .fast : .accurate
            req.usesLanguageCorrection = !fast
            try VNImageRequestHandler(cgImage: image).perform([req])
            return (req.results ?? [])
                .sorted { $0.boundingBox.minY > $1.boundingBox.minY }
                .compactMap { o -> OCRLine? in
                    guard let s = o.topCandidates(1).first?.string else { return nil }
                    let b = o.boundingBox
                    return OCRLine(text: s, center: CGPoint(x: frame.minX + b.midX * frame.width,
                                                            y: frame.minY + b.midY * frame.height))
                }
        }.value
    }

    static func text(_ rect: CGRect) async throws -> String {
        let img = try await capture(rect)
        return try await lines(in: img, frame: rect).map(\.text).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Region selection

final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

final class SelectionView: NSView {
    var onFinish: ((CGRect?) -> Void)?
    var hint = ""
    private var start: NSPoint?, current: NSPoint?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() { window?.makeFirstResponder(self) }

    private var selection: NSRect? {
        guard let s = start, let c = current else { return nil }
        return NSRect(x: min(s.x, c.x), y: min(s.y, c.y), width: abs(s.x - c.x), height: abs(s.y - c.y))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill(); bounds.fill()
        if let sel = selection {
            NSColor.clear.setFill(); sel.fill(using: .copy)
            NSColor.systemPink.setStroke()
            let path = NSBezierPath(rect: sel); path.lineWidth = 2; path.stroke()
        }
        let text = "\(hint)  ·  Esc to cancel" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 18, weight: .semibold),
                                                    .foregroundColor: NSColor.white]
        let size = text.size(withAttributes: attrs)
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.maxY - 90), withAttributes: attrs)
    }
    override func mouseDown(with e: NSEvent) { start = convert(e.locationInWindow, from: nil); current = start; needsDisplay = true }
    override func mouseDragged(with e: NSEvent) { current = convert(e.locationInWindow, from: nil); needsDisplay = true }
    override func mouseUp(with e: NSEvent) {
        if let sel = selection, sel.width > 8, sel.height > 8, let w = window { onFinish?(w.convertToScreen(sel)) }
        else { onFinish?(nil) }
    }
    override func keyDown(with e: NSEvent) { if e.keyCode == UInt16(kVK_Escape) { onFinish?(nil) } }
}

@MainActor
final class RegionSelector {
    private var windows: [NSWindow] = []
    private var done: ((CGRect?) -> Void)?

    func begin(hint: String, _ done: @escaping (CGRect?) -> Void) {
        guard windows.isEmpty else { return }
        self.done = done
        NSApp.windows.filter { $0.className.contains("MenuBarExtra") }.forEach { $0.orderOut(nil) }
        NSApp.activate(ignoringOtherApps: true)
        for screen in NSScreen.screens {
            let w = KeyWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.level = .screenSaver; w.isOpaque = false; w.backgroundColor = .clear
            w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            w.isReleasedWhenClosed = false
            let v = SelectionView(frame: NSRect(origin: .zero, size: screen.frame.size))
            v.hint = hint
            v.onFinish = { [weak self] r in self?.finish(r) }
            w.contentView = v
            w.makeKeyAndOrderFront(nil)
            windows.append(w)
        }
        NSCursor.crosshair.push()
    }

    private func finish(_ r: CGRect?) {
        NSCursor.pop()
        windows.forEach { $0.orderOut(nil) }
        windows = []
        let d = done; done = nil
        d?(r)
    }
}

// MARK: - Global hotkeys

enum HotKeys {
    static var handler: ((UInt32) -> Void)?
    private static var refs: [EventHotKeyRef?] = []
    private static var pickRefs: [EventHotKeyRef] = []
    private static let sig = OSType(0x4B524C4E) // 'KRLN'

    static let scanDaily: UInt32 = 1, setDailyBox: UInt32 = 2, toggleParty: UInt32 = 3, setPartyBox: UInt32 = 4
    static let escapeID: UInt32 = 100
    /// IDs 11...20 mean "pick answer 1...10".
    static func pickNumber(_ id: UInt32) -> Int? { (11...20).contains(id) ? Int(id) - 10 : nil }

    static func register() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKeys.handler?(id) }
            return noErr
        }, 1, &spec, nil, nil)

        let ck = cmdKey | optionKey, sck = cmdKey | optionKey | shiftKey
        for (id, key, mods) in [(scanDaily, kVK_ANSI_K, ck), (setDailyBox, kVK_ANSI_K, sck),
                                (toggleParty, kVK_ANSI_P, ck), (setPartyBox, kVK_ANSI_P, sck)] {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: sig, id: id),
                                GetApplicationEventTarget(), 0, &ref)
            refs.append(ref)
        }
    }

    /// Claims 1–9, 0 (=10) and Esc system-wide. Only on while the answer bar is showing.
    static func enablePicks() {
        guard pickRefs.isEmpty else { return }
        let row = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                   kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_0]
        let pad = [kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5,
                   kVK_ANSI_Keypad6, kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9, kVK_ANSI_Keypad0]
        var keys: [(Int, UInt32)] = []
        for i in 0..<10 { keys.append((row[i], UInt32(11 + i))); keys.append((pad[i], UInt32(11 + i))) }
        keys.append((kVK_Escape, escapeID))
        for (key, id) in keys {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key), 0, EventHotKeyID(signature: sig, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { pickRefs.append(ref) }
            else { DebugLog.write("hotkey key=\(key) id=\(id) not registered: status \(status)") }
        }
        // macOS won't reliably hand plain Esc to a global hotkey, so also watch for it directly.
        // (Needs the Accessibility permission the app already uses for typing.)
        if escMonitor == nil {
            escMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { e in
                if e.keyCode == UInt16(kVK_Escape) { DispatchQueue.main.async { HotKeys.handler?(escapeID) } }
            }
        }
    }
    private static var escMonitor: Any?

    static func disablePicks() {
        pickRefs.forEach { UnregisterEventHotKey($0) }
        pickRefs.removeAll()
        if let m = escMonitor { NSEvent.removeMonitor(m); escMonitor = nil }
    }
}

// MARK: - Typing into the game

enum Typer {
    static func ensureTrusted() -> Bool {
        let opt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        return AXIsProcessTrustedWithOptions([opt: true] as CFDictionary)
    }

    static func type(_ text: String, pressReturn: Bool) {
        DispatchQueue.global(qos: .userInteractive).async {
            let src = CGEventSource(stateID: .hidSystemState)
            usleep(40_000)   // let the number key come back up first
            for ch in text {
                let units = Array(String(ch).utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []
                    e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
                    e.post(tap: .cghidEventTap)
                }
                usleep(4_000)
            }
            if pressReturn {
                usleep(25_000)
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_Return), keyDown: down)
                    e?.flags = []
                    e?.post(tap: .cghidEventTap)
                }
            }
        }
    }
}

// MARK: - State

@MainActor
final class Hunter: ObservableObject {
    static let shared = Hunter()

    @Published var mode: Mode = .daily
    @Published var partyActive = false
    @Published var typed = ""
    @Published var detectedPrompt = ""
    @Published var goal = ""
    @Published var results: [Candidate] = []
    @Published var ranked = false          // daily: numbers appear only once the final order is set
    @Published var used: Set<UUID> = []
    @Published var status = ""
    @Published var timing = ""
    @Published var busy = false
    @Published var error: String?

    @Published var dailyModel = UserDefaults.standard.string(forKey: "dailyModel") ?? "sonnet" {
        didSet { UserDefaults.standard.set(dailyModel, forKey: "dailyModel") }
    }
    @Published var partyModel = UserDefaults.standard.string(forKey: "partyModel") ?? "haiku" {
        didSet { UserDefaults.standard.set(partyModel, forKey: "partyModel") }
    }
    @Published var pressReturn = UserDefaults.standard.object(forKey: "pressReturn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pressReturn, forKey: "pressReturn") }
    }

    private var run: HedgedRun?
    private var generation = 0
    private var watcher: Task<Void, Never>?
    private var partyPromptTokens: Set<String> = []
    private var partyPromptText = ""
    private var confirmedTokens: Set<String> = []   // screen text of the prompt the current list belongs to
    private var t0 = Date(), tRead = 0.0, tFirst: Double?
    let selector = RegionSelector()

    /// What the number keys point at. Party mode hides answers already said, so 1 is always fresh.
    var choices: [Candidate] { mode == .party ? results.filter { !used.contains($0.id) } : results }
    var canPick: Bool { mode == .party || ranked }

    func pick(_ n: Int) {
        guard canPick else { return }
        let list = choices
        guard n >= 1, n <= list.count else { return }
        let c = list[n - 1]
        guard Typer.ensureTrusted() else {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(c.answer, forType: .string)
            error = "To type answers for you, turn on Krillion Hunter in System Settings → Privacy & Security → Accessibility. (\"\(c.answer)\" is copied for now.)"
            return
        }
        used.insert(c.id)
        Typer.type(c.answer, pressReturn: pressReturn)
    }

    func escape() { partyActive ? stopParty() : Overlay.shared.hide() }

    func chooseArea(_ m: Mode, then: (() -> Void)? = nil) {
        let hint = m == .daily ? "Drag a box around the Krillion prompt"
                               : "Drag a box around the Puffer Party prompt panel"
        selector.begin(hint: hint) { rect in
            guard let rect else { return }
            Prefs.setRegion(rect, m)
            then?()
        }
    }

    // MARK: Daily / Unlimited

    func scanDaily() {
        if partyActive { stopParty() }
        mode = .daily
        guard let rect = Prefs.region(.daily) else { chooseArea(.daily) { [weak self] in self?.scanDaily() }; return }
        let gen = reset(status: "Reading screen…")
        Overlay.shared.show(near: rect)
        Task {
            do {
                let text = try await ScreenReader.text(rect)
                guard gen == generation else { return }
                guard !text.isEmpty else { throw HuntError.noText }
                tRead = Date().timeIntervalSince(t0)
                detectedPrompt = Text2.oneLine(text)
                startDaily(ClaudeCode.dailyRequest(screenText: text, typed: nil, count: 50), cacheText: text, gen: gen)
            } catch {
                guard gen == generation else { return }
                fail(error)
            }
        }
    }

    func huntTyped() {
        let q = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        if partyActive { stopParty() }
        mode = .daily
        let gen = reset(status: "Asking Claude…")
        detectedPrompt = q
        startDaily(ClaudeCode.dailyRequest(screenText: nil, typed: q, count: 50), cacheText: q, gen: gen)
    }

    private func startDaily(_ input: String, cacheText: String, gen: Int) {
        if let hit = AnswerCache.lookup(cacheText, .daily) {
            detectedPrompt = hit.prompt; results = hit.items; ranked = true; busy = false; status = ""
            timing = "from cache · read \(fmt(tRead))"
            return
        }
        status = "Finding the Krillion…"
        var seen = Set<String>()
        run = ClaudeCode.hedgedStream(input, model: dailyModel,
            onPrompt: { [weak self] p, _ in
                guard let self, gen == self.generation else { return }
                if let p { self.detectedPrompt = p } else { self.fail(HuntError.noText) }
            },
            onItem: { [weak self] o in
                guard let self, gen == self.generation else { return }
                let c = Candidate(o)
                guard seen.insert(Text2.tokens(c.answer).joined()).inserted else { return }
                self.results.append(c)
            },
            onFirstText: { [weak self] in
                guard let self, gen == self.generation else { return }
                self.tFirst = Date().timeIntervalSince(self.t0)
            },
            onDone: { [weak self] err in
                guard let self, gen == self.generation else { return }
                if let err { self.error = err.localizedDescription }
                if self.results.isEmpty { self.busy = false; self.status = ""; return }
                self.status = "Ranking…"
                Task { await self.rankDaily(gen: gen, cacheText: cacheText) }
            })
    }

    private func rankDaily(gen: Int, cacheText: String) async {
        let pv = await Wikipedia.pageviews(for: results.compactMap { $0.wiki })
        guard gen == generation else { return }
        var cands = results
        for i in cands.indices { if let w = cands[i].wiki { cands[i].pageviews = pv[w] } }
        withAnimation(.easeInOut(duration: 0.2)) { results = Ranker.krillion(cands) }
        ranked = true; busy = false; status = ""
        timing = "read \(fmt(tRead)) · first \(fmt(tFirst)) · ready \(fmt(Date().timeIntervalSince(t0)))"
        AnswerCache.store(cacheText, .daily, prompt: detectedPrompt, items: results)
    }

    // MARK: Puffer Party

    func toggleParty() { partyActive ? stopParty() : startParty() }

    func startParty() {
        guard let rect = Prefs.region(.party) else { chooseArea(.party) { [weak self] in self?.startParty() }; return }
        run?.cancel()
        generation += 1
        mode = .party; partyActive = true
        results = []; used = []; error = nil; detectedPrompt = ""; goal = ""; timing = ""
        partyPromptTokens = []; partyPromptText = ""; confirmedTokens = []
        busy = true; status = "Watching for a prompt…"
        Overlay.shared.show(near: rect)
        watcher?.cancel()
        watcher = Task { [weak self] in await self?.partyLoop(rect) }
    }

    func stopParty() {
        partyActive = false
        watcher?.cancel(); watcher = nil
        run?.cancel()
        busy = false; status = ""
        Overlay.shared.hide()
    }

    private func partyLoop(_ rect: CGRect) async {
        var tick = 0
        while partyActive && !Task.isCancelled {
            do {
                let img = try await ScreenReader.capture(rect)
                let text = try await ScreenReader.lines(in: img, frame: rect).map(\.text).joined(separator: "\n")
                lastPromptImage = img
                partyPrompt(text)
                if tick % 2 == 1, !results.isEmpty { try await markSaidAnswers(promptRect: rect) }
            } catch let e as HuntError {
                if case .screenPermission = e { fail(e); stopParty(); Overlay.shared.show(near: rect); return }
            } catch {}
            tick += 1
            try? await Task.sleep(nanoseconds: 450_000_000)
        }
    }

    /// Starts a new answer list whenever the prompt panel's text changes.
    private var lastPromptImage: CGImage?

    private func partyPrompt(_ text: String) {
        let tokens = Set(Text2.tokens(text))
        guard Text2.contentKey(text).count >= 2 else { return }            // nothing prompt-like on screen
        if !partyPromptTokens.isEmpty, Text2.jaccard(tokens, partyPromptTokens) >= 0.8 { return }  // same prompt
        partyPromptTokens = tokens; partyPromptText = text

        // The prompt we already have answers for came back (e.g. a dialog that covered it closed):
        // keep the list and drop any check still running on the covering text.
        if !confirmedTokens.isEmpty, Text2.jaccard(tokens, confirmedTokens) >= 0.8 {
            run?.cancel(); generation += 1
            busy = false; status = ""
            return
        }

        run?.cancel()
        generation += 1
        let gen = generation
        t0 = Date(); tRead = 0; tFirst = nil

        if let hit = AnswerCache.lookup(text, .party) {
            detectedPrompt = hit.prompt; results = hit.items; used = []; error = nil; goal = ""
            busy = false; status = ""; timing = "from cache · instant"
            confirmedTokens = tokens
            return
        }
        DebugLog.write("party: new text in prompt box: \(Text2.oneLine(text))")
        if let img = lastPromptImage { DebugLog.saveImage(img, name: "KrillionHunter-prompt-box.png") }
        // Keep the current list until Claude confirms this text is really a game prompt:
        // a notification or dialog covering the panel must not wipe your answers.
        busy = true; status = "New prompt…"
        var seen = Set<String>()
        var swapped = false
        let swapIn = { [weak self] in
            guard let self, !swapped else { return }
            swapped = true
            self.results = []; self.used = []; self.error = nil; self.goal = ""
            self.confirmedTokens = tokens
        }
        run = ClaudeCode.hedgedStream(ClaudeCode.partyRequest(screenText: text, count: 120), model: partyModel,
                                     backupModel: partyModel == "haiku" ? "sonnet" : "haiku",
            onPrompt: { [weak self] p, g in
                guard let self, gen == self.generation else { return }
                DebugLog.write("party: Claude read it as prompt=\(p ?? "nil (not a prompt)") goal=\(g ?? "-")")
                guard let p else { self.busy = false; self.status = ""; return }   // not a prompt: keep old list
                swapIn()
                self.detectedPrompt = p
                self.goal = g ?? ""
            },
            onItem: { [weak self] o in
                guard let self, gen == self.generation else { return }
                swapIn()
                var c = Candidate(o)
                guard c.confidence >= 6, seen.insert(Text2.tokens(c.answer).joined()).inserted else { return }
                c.score = Double(c.confidence)
                self.results.append(c)
                if self.results.count == 1 {
                    let backup = (self.run?.hedged ?? false) ? " (backup request)" : ""
                    self.timing = "first answer \(self.fmt(Date().timeIntervalSince(self.t0)))\(backup)"
                }
            },
            onFirstText: {},
            onDone: { [weak self] err in
                guard let self, gen == self.generation else { return }
                self.busy = false; self.status = ""
                guard swapped else { if let err { self.error = err.localizedDescription }; return }
                if let err { self.error = err.localizedDescription }
                self.timing += " · all \(self.results.count) in \(self.fmt(Date().timeIntervalSince(self.t0)))"
                AnswerCache.store(text, .party, prompt: self.detectedPrompt, items: self.results)
            })
    }

    /// Reads the whole screen (minus the prompt panel and this app) and hides any answer already said.
    private func markSaidAnswers(promptRect: CGRect) async throws {
        guard let screen = ScreenReader.screen(for: promptRect) else { return }
        let img = try await ScreenReader.capture(screen.frame, maxScale: 1.5)
        let lines = try await ScreenReader.lines(in: img, frame: screen.frame)
        let text = " " + lines.filter { !promptRect.insetBy(dx: -4, dy: -4).contains($0.center) }
            .map { Text2.tokens($0.text).joined(separator: " ") }
            .joined(separator: " | ") + " "
        let compact = text.replacingOccurrences(of: " ", with: "")
        var newlyUsed: [UUID] = []
        for c in results where !used.contains(c.id) {
            let words = Text2.tokens(c.answer)
            guard !words.isEmpty else { continue }
            let phrase = " " + words.joined(separator: " ") + " "
            if text.contains(phrase) || (words.count > 1 && compact.contains(words.joined())) {
                newlyUsed.append(c.id)
            }
        }
        if !newlyUsed.isEmpty {
            used.formUnion(newlyUsed)
            let names = results.filter { newlyUsed.contains($0.id) }.map(\.answer)
            DebugLog.write("party: seen on screen, marked as said: \(names.joined(separator: ", "))")
        }
    }

    // MARK: Helpers

    private func reset(status: String) -> Int {
        run?.cancel()
        generation += 1
        busy = true; error = nil; results = []; detectedPrompt = ""; goal = ""; used = []; ranked = false
        timing = ""; tFirst = nil; t0 = Date(); tRead = 0
        self.status = status
        return generation
    }

    private func fail(_ e: Error) { error = e.localizedDescription; busy = false; status = "" }

    func fmt(_ t: Double?) -> String { t.map { String(format: "%.1fs", $0) } ?? "–" }
}

// MARK: - Floating overlay at the top of the screen

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct SizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) { value = nextValue() }
}

@MainActor
final class Overlay: NSObject, NSWindowDelegate {
    static let shared = Overlay()
    private var panel: OverlayPanel?
    private var resizing = false

    func show(near rect: CGRect?) {
        let p = panel ?? build()
        if let o = Prefs.overlayOrigin, NSScreen.screens.contains(where: { $0.frame.contains(o) }) {
            p.setFrameTopLeftPoint(o)
        } else {
            let screen = rect.flatMap { ScreenReader.screen(for: $0) }
                ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                p.setFrameTopLeftPoint(NSPoint(x: vf.midX - p.frame.width / 2, y: vf.maxY - 6))
            }
        }
        p.orderFrontRegardless()
        HotKeys.enablePicks()
    }

    func hide() {
        panel?.orderOut(nil)
        HotKeys.disablePicks()
    }

    fileprivate func fit(_ size: CGSize) {
        guard let p = panel, size.height > 0 else { return }
        let top = p.frame.maxY
        resizing = true
        p.setFrame(NSRect(x: p.frame.minX, y: top - size.height, width: size.width, height: size.height), display: true)
        resizing = false
    }

    // Remember where you drag the bar.
    func windowDidMove(_ notification: Notification) {
        guard !resizing, let p = panel, p.isVisible else { return }
        Prefs.overlayOrigin = NSPoint(x: p.frame.minX, y: p.frame.maxY)
    }

    private func build() -> OverlayPanel {
        let p = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 660, height: 80),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false; p.backgroundColor = .clear; p.hasShadow = true
        p.isMovableByWindowBackground = true
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.delegate = self
        let host = NSHostingView(rootView: OverlayView(hunter: .shared, onSize: { [weak self] s in self?.fit(s) }))
        host.sizingOptions = []
        p.contentView = host
        panel = p
        return p
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? 600
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > 0 && x + sz.width > maxW { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
        return CGSize(width: maxW, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x > bounds.minX && x + sz.width > bounds.maxX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

struct OverlayView: View {
    @ObservedObject var hunter: Hunter
    var onSize: (CGSize) -> Void

    private var party: Bool { hunter.mode == .party }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "fish.fill").foregroundStyle(.pink)
                Text(party ? "PARTY" : "KRILLION")
                    .font(.caption2.weight(.heavy)).tracking(1.5)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background((party ? Color.orange : Color.pink).opacity(0.25), in: RoundedRectangle(cornerRadius: 4))
                Text(hunter.detectedPrompt.isEmpty ? hunter.status : hunter.detectedPrompt)
                    .font(.headline).lineLimit(1).truncationMode(.tail)
                if party, !hunter.goal.isEmpty, hunter.goal != "any" {
                    Text(hunter.goal.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                if hunter.busy {
                    Text(hunter.status).font(.caption).foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                }
                Button { hunter.escape() } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help(party ? "Stop party mode" : "Hide")
            }
            if let e = hunter.error {
                Text(e).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            let list = Array(hunter.choices.prefix(party ? 10 : 20))
            if !list.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, c in chip(i + 1, c) }
                }
                HStack(spacing: 4) {
                    if party {
                        Text("\(hunter.used.count) said · 1 = safest unused · Esc stops party")
                    } else if hunter.ranked {
                        Text("1 = most likely Krillion · press 1–9 to type\(hunter.pressReturn ? " & submit" : "") · Esc hide")
                    } else {
                        Text("Ranking… numbers appear when the order is final")
                    }
                    Spacer()
                    Text(hunter.timing).monospacedDigit()
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(width: 660, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .background(GeometryReader { g in Color.clear.preference(key: SizeKey.self, value: g.size) })
        .onPreferenceChange(SizeKey.self) { onSize($0) }
    }

    private func chip(_ n: Int, _ c: Candidate) -> some View {
        let isUsed = hunter.used.contains(c.id)
        let numbered = hunter.canPick && n <= 10
        let hot = numbered && n <= 3
        return Button { hunter.pick(n) } label: {
            HStack(spacing: 5) {
                if numbered {
                    Text(n == 10 ? "0" : "\(n)")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Color.primary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                }
                Text(c.answer)
                    .font(hot ? .body.weight(.semibold) : .body)
                    .strikethrough(isUsed)
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(hot ? (party ? Color.orange : Color.pink).opacity(0.28) : Color.primary.opacity(0.08), in: Capsule())
            .opacity(isUsed ? 0.45 : 1)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!hunter.canPick)
        .help(helpText(c))
    }

    private func helpText(_ c: Candidate) -> String {
        if party { return "confidence \(c.confidence)/10 · familiarity \(c.familiarity)" }
        var s = "familiarity \(c.familiarity) · fun \(c.fun)/10"
        if c.tooClever { s += " · too clever" }
        if let v = c.pageviews { s += " · \(v.formatted()) Wikipedia views/30d" }
        return s
    }
}

// MARK: - Menu-bar dropdown

struct MenuView: View {
    @ObservedObject var hunter: Hunter

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "fish.fill").foregroundStyle(.pink)
                Text("Krillion Hunter").font(.headline)
                Spacer()
                Menu {
                    Picker("Krillion model", selection: $hunter.dailyModel) {
                        Text("Smarter (Sonnet)").tag("sonnet")
                        Text("Fastest (Haiku)").tag("haiku")
                    }
                    Picker("Party model", selection: $hunter.partyModel) {
                        Text("Fastest (Haiku)").tag("haiku")
                        Text("Smarter (Sonnet)").tag("sonnet")
                    }
                    Toggle("Press Return after typing", isOn: $hunter.pressReturn)
                    Divider()
                    Button("Clear saved answers") { AnswerCache.clear() }
                    Button("Quit Krillion Hunter") { NSApp.terminate(nil) }
                } label: { Image(systemName: "gearshape") }
                .menuStyle(.borderlessButton).fixedSize()
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button { hunter.scanDaily() } label: { Label("Find the Krillion  ⌥⌘K", systemImage: "sparkle.magnifyingglass") }
                        Button("Set box") { hunter.chooseArea(.daily) }.help("⇧⌥⌘K")
                    }
                    HStack {
                        Button { hunter.toggleParty() } label: {
                            Label(hunter.partyActive ? "Stop Puffer Party  ⌥⌘P" : "Puffer Party  ⌥⌘P",
                                  systemImage: hunter.partyActive ? "stop.circle" : "balloon")
                        }
                        Button("Set box") { hunter.chooseArea(.party) }.help("⇧⌥⌘P")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                TextField("…or type a prompt", text: $hunter.typed)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { hunter.huntTyped() }
                Button("Hunt") { hunter.huntTyped() }
                    .disabled(hunter.typed.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if hunter.busy {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text(hunter.status).foregroundStyle(.secondary) }
            }
            if let e = hunter.error { Text(e).foregroundStyle(.red).font(.callout).fixedSize(horizontal: false, vertical: true) }

            if !hunter.choices.isEmpty {
                Text(hunter.detectedPrompt).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(hunter.choices.enumerated()), id: \.element.id) { i, c in
                            HStack {
                                Text("\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                    .frame(width: 22, alignment: .trailing)
                                Text(c.answer).fontWeight(i < 3 ? .semibold : .regular)
                                Spacer()
                                if hunter.mode == .daily && hunter.ranked {
                                    Text("\(Int(c.score))").font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }
            if !hunter.timing.isEmpty { Text(hunter.timing).font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(12)
        .frame(width: 380)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        HotKeys.handler = { id in
            Task { @MainActor in
                let h = Hunter.shared
                if let n = HotKeys.pickNumber(id) { h.pick(n); return }
                switch id {
                case HotKeys.escapeID: h.escape()
                case HotKeys.scanDaily: h.scanDaily()
                case HotKeys.setDailyBox: h.chooseArea(.daily) { h.scanDaily() }
                case HotKeys.toggleParty: h.toggleParty()
                case HotKeys.setPartyBox: h.chooseArea(.party) { if !h.partyActive { h.startParty() } }
                default: break
                }
            }
        }
        HotKeys.register()
        DebugLog.write("launch pid=\(getpid()) path=\(Bundle.main.bundlePath) screenPreflight=\(CGPreflightScreenCaptureAccess()) axTrusted=\(AXIsProcessTrusted())")
        // Ask once at launch, so macOS lists this exact build under Screen Recording.
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
    }
}

#if !HARNESS
@main
struct KrillionHunterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var hunter = Hunter.shared

    var body: some Scene {
        MenuBarExtra {
            MenuView(hunter: hunter)
        } label: {
            Image(systemName: "fish.fill")
        }
        .menuBarExtraStyle(.window)
    }
}
#endif
