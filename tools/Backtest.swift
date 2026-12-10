// Backtest: how often does Krillion Hunter find the real Krillion for past prompts?
// Built by tools/backtest.sh together with Sources/KrillionHunter.swift (compiled with -D HARNESS).
//
//   backtest gen OUT.jsonl [--model sonnet] [--jobs 3] [--limit N]
//       Runs the daily requests for every past prompt (its own Krillion hidden from the examples)
//       and saves every answer with Wikipedia views. Resumes: prompts already in OUT are skipped.
//   backtest score OUT.jsonl [--tune] [--legacy]
//       Ranks the saved answers and reports where the real Krillion landed. --tune searches the
//       ranker weights; --legacy also scores with the old ranker, for comparison.

import Foundation

struct Record: Codable {
    let prompt: String
    let krillion: String
    let setSize: Int?
    let items: [Candidate]
    let error: String?
}

@main
struct Backtest {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        func opt(_ name: String) -> String? { args.firstIndex(of: name).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        guard args.count >= 2 else {
            print("usage: backtest gen|score FILE.jsonl [--model M] [--jobs N] [--limit N] [--tune] [--legacy]")
            exit(2)
        }
        let file = URL(fileURLWithPath: args[1])
        switch args[0] {
        case "gen":
            await generate(file, model: opt("--model") ?? "sonnet", jobs: Int(opt("--jobs") ?? "") ?? 3,
                           limit: Int(opt("--limit") ?? ""))
        #if !BASELINE
        case "score":
            score(load(file), tune: args.contains("--tune"), legacy: args.contains("--legacy"))
        #endif
        default:
            print("unknown command \(args[0])"); exit(2)
        }
    }

    static func load(_ file: URL) -> [Record] {
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Record.self, from: Data($0.utf8)) }
    }

    // MARK: Generate

    @MainActor
    static func ask(_ prompt: String, model: String) async -> (items: [Candidate], setSize: Int?, error: String?) {
        await withCheckedContinuation { cont in
            var items: [Candidate] = [], setSize: Int?, seen = Set<String>()
            let shards = ClaudeCode.dailyShards(screenText: nil, typed: prompt, model: model, holdOut: prompt)
            _ = ClaudeCode.fanOut(shards,
                onPrompt: { _, extra in setSize = extra.flatMap { Int($0.filter(\.isNumber)) } },
                onItem: { o in
                    let c = Candidate(o)
                    if seen.insert(Text2.tokens(c.answer).joined()).inserted { items.append(c) }
                },
                onFirstText: {},
                onDone: { e in cont.resume(returning: (items, setSize, e?.localizedDescription)) })
        }
    }

    @MainActor
    static func generate(_ file: URL, model: String, jobs: Int, limit: Int?) async {
        let done = Set(load(file).filter { $0.error == nil }.map(\.prompt))
        var todo = KrillionHistory.all.filter { !done.contains($0.prompt) }
        if let limit { todo = Array(todo.prefix(limit)) }
        print("\(todo.count) prompts to run (\(done.count) already in \(file.lastPathComponent)), model \(model), \(jobs) at a time")
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let out = try! FileHandle(forWritingTo: file)
        out.seekToEndOfFile()

        var next = 0, finished = 0
        await withTaskGroup(of: Void.self) { group in
            @MainActor func start() {
                guard next < todo.count else { return }
                let ex = todo[next]; next += 1
                group.addTask { @MainActor in
                    let t0 = Date()
                    let r = await ask(ex.prompt, model: model)
                    var items = r.items
                    let views = await Wikipedia.pageviews(for: items.compactMap(\.wiki))
                    for i in items.indices { if let w = items[i].wiki { items[i].pageviews = views[w] } }
                    let rec = Record(prompt: ex.prompt, krillion: ex.krillion, setSize: r.setSize, items: items, error: r.error)
                    out.write(try! JSONEncoder().encode(rec)); out.write(Data("\n".utf8))
                    finished += 1
                    #if BASELINE
                    let found = false
                    #else
                    let found = items.contains { KrillionMatch.hit($0, ex.krillion) }
                    #endif
                    print(String(format: "[%2d/%d] %@ %4.0fs %3d answers  %@ → %@%@", finished, todo.count,
                                 found ? "HIT " : "    ", Date().timeIntervalSince(t0), items.count,
                                 ex.prompt, ex.krillion, r.error.map { "  ERROR \($0)" } ?? ""))
                }
            }
            for _ in 0..<jobs { start() }
            while await group.next() != nil { start() }
        }
        try? out.close()
    }

    // MARK: Score

    #if !BASELINE
    /// The ranker before the backtest existed (rarity^1.5, no-Wikipedia penalty, band nudge), for comparison.
    static func legacyRank(_ items: [Candidate], setSize: Int?) -> [Candidate] {
        let closed = (setSize ?? 1000) <= 60
        let valid = items.filter { $0.confidence >= 6 }
        return (valid.isEmpty ? items : valid).map { c in
            var c = c
            var fam = Double(c.familiarity)
            if let v = c.pageviews { fam = 0.5 * fam + 0.5 * max(0, min(100, (log10(Double(v) + 1) - 2) * 25)) }
            let rarity = 1 - fam / 100
            c.score = 100 * pow(rarity, closed ? 2.5 : 1.5) * (0.6 + 0.04 * Double(c.fun))
                * (c.confidence >= 8 ? 1 : 0.75) * (c.tooClever ? 0.55 : 1) * (c.wiki == nil ? 0.85 : 1)
                * (1 - 0.04 * Double(c.tier ?? 0))
            return c
        }.sorted { $0.score > $1.score }
    }

    struct Result { var hit10 = 0, hit20 = 0, found = 0, mrr = 0.0, ranks: [(String, String, Int?)] = [] }

    static func evaluate(_ recs: [Record], rank: (Record) -> [Candidate]) -> Result {
        var r = Result()
        for rec in recs {
            let inPool = rec.items.contains { KrillionMatch.hit($0, rec.krillion) }
            if inPool { r.found += 1 }
            let pos = rank(rec).firstIndex { KrillionMatch.hit($0, rec.krillion) }.map { $0 + 1 }
            if let pos {
                if pos <= 10 { r.hit10 += 1 }
                if pos <= 20 { r.hit20 += 1 }
                r.mrr += 1 / Double(pos)
            }
            r.ranks.append((rec.prompt, rec.krillion, pos))
        }
        r.mrr /= Double(max(1, recs.count))
        return r
    }

    static func line(_ name: String, _ r: Result, _ n: Int) -> String {
        name.padding(toLength: 16, withPad: " ", startingAt: 0)
            + String(format: "found anywhere %2d/%d · top 10 %2d · top 20 %2d · MRR %.3f", r.found, n, r.hit10, r.hit20, r.mrr)
    }

    static func score(_ all: [Record], tune: Bool, legacy: Bool) {
        let recs = all.filter { $0.error == nil }
        guard !recs.isEmpty else { print("no records"); return }
        let n = recs.count
        let avg = Double(recs.map(\.items.count).reduce(0, +)) / Double(n)
        print(String(format: "%d prompts, %.0f answers each on average\n", n, avg))
        if legacy { print(line("old ranker", evaluate(recs) { legacyRank($0.items, setSize: $0.setSize) }, n)) }
        let current = evaluate(recs) { Ranker.krillion($0.items, setSize: $0.setSize) }
        print(line("current ranker", current, n))
        // Some past Krillions are named in the fixed prompt text (patterns, band examples), so those
        // prompts can see their own answer. "Clean" leaves them out.
        let clean = recs.filter { rec in
            !ClaudeCode.dailyShards(screenText: nil, typed: rec.prompt, model: "x", holdOut: rec.prompt)
                .contains { $0.input.localizedCaseInsensitiveContains(rec.krillion) }
        }
        print("\nClean (\(n - clean.count) prompts left out whose Krillion is named in the prompt text):")
        if legacy { print(line("old ranker", evaluate(clean) { legacyRank($0.items, setSize: $0.setSize) }, clean.count)) }
        print(line("current ranker", evaluate(clean) { Ranker.krillion($0.items, setSize: $0.setSize) }, clean.count))
        print("\nWhere the Krillion was found:")
        for (p, k, pos) in current.ranks where pos != nil { print("  #\(pos!)  \(k)  (\(p))") }
        let pooledOut = recs.filter { rec in rec.items.contains { KrillionMatch.hit($0, rec.krillion) } }
            .filter { rec in !Ranker.krillion(rec.items, setSize: rec.setSize).contains { KrillionMatch.hit($0, rec.krillion) } }
        for rec in pooledOut { print("  (dropped as low-confidence) \(rec.krillion)  (\(rec.prompt))") }

        guard tune else { return }
        // Grid search. With only a handful of hits this overfits easily, so it optimises the smooth
        // MRR and ties go to the setting closest to the defaults.
        var best: [(Double, Int, Ranker.Weights)] = []
        for peak in [0.0, 3, 8, 15, 25] {
        for width in [8.0, 15, 25, 40] {
        for lowStretch in [1.0, 3, 100] {
        for viewWeight in [0.0, 0.3, 0.5] {
        for fun in [0.0, 0.04, 0.08] {
        for surprise in [0.0, 0.04, 0.08] {
        for twistBoost in [1.0, 1.2, 1.5] {
        for noWiki in [0.85, 1.0] {
            var w = Ranker.Weights()
            (w.peak, w.width, w.lowStretch, w.viewWeight) = (peak, width, lowStretch, viewWeight)
            (w.fun, w.surprise, w.twistBoost, w.noWiki) = (fun, surprise, twistBoost, noWiki)
            let r = evaluate(clean) { Ranker.krillion($0.items, setSize: $0.setSize, weights: w) }
            best.append((r.mrr, r.hit10, w))
        }}}}}}}}
        best.sort { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 > $1.1 }
        print("\nBest weights on the clean set (by MRR):")
        for (mrr, h10, w) in best.prefix(8) { print(String(format: "  MRR %.3f top10 %2d  ", mrr, h10) + w.description) }
    }
    #endif
}
