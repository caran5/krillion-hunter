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
    let familiarity: Int        // 1 (no player would type it here) ... 100 (everyone types it)
    let fun: Int                // 1...10, how satisfying it is to land on
    var surprise: Int?          // 1...10, how surprising it is that it counts (nil in old cached lists)
    let tooClever: Bool         // the stock "obscure" pick
    let confidence: Int         // 1...10, sure it's valid and in a standard list
    var pageviews: Int?         // last 30 days, English Wikipedia
    var score: Double           // ranking score, higher = pick first
    var tier: Int?              // which parallel request (shard) produced it; see ClaudeCode.Band
    var round: Int?             // 0 = first list, 1+ = added by "More"

    init(_ o: [String: Any]) {
        tier = o["tier"] as? Int
        func int(_ k: String, _ d: Int) -> Int { (o[k] as? Int) ?? (o[k] as? Double).map { Int($0) } ?? d }
        answer = (o["a"] as? String) ?? ""
        wiki = (o["w"] as? String).flatMap { $0.isEmpty || $0 == "null" ? nil : $0 }
        familiarity = max(1, min(100, int("f", 50)))
        fun = max(1, min(10, int("fun", 5)))
        surprise = (o["s"] as? Int).map { max(1, min(10, $0)) }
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

// MARK: - Past Krillions (calibration examples for the model)

/// Real Krillions from Dives #135–#145 (Nov 27 – Dec 7, 2026), with answers most players gave
/// (which scored low). They show where the gem actually sits: for open categories, a real deep cut with
/// a quirky story; for small closed sets, the member people rarely write about.
enum KrillionHistory {
    static let raw = """
    Name a fruit that's fuzzy, hairy, or spiky on the outside => Annatto | Kiwi, Peach
    Name a live-action movie released in the 2010s => The Other Side of the Wind | Inception, Interstellar
    Name a way to travel in or on water => Pumpkin boat | Canoe, Kayak
    Name a sport where you're allowed to kick your opponent => Bartitsu | Karate, Taekwondo
    Name a job that involves drawing => Mambabatok | Animator, Illustrator
    Name a song on a movie soundtrack from Disney, Pixar, DreamWorks or Illumination => Whistle Stop | Let It Go, Hakuna Matata
    Name a term for a division of land (like a country) => Condominium | County, State
    Name a green fruit or vegetable => Luffa | Kiwi, Okra
    Name a city in South America, Central America, Mexico, or the Caribbean => Fordlândia | Mexico City, Rio de Janeiro
    Name a musician who has passed away and still has 1 million monthly Spotify listeners => Samuel E. Wright | Michael Jackson, XXXTENTACION
    Name a player who won a league title in the NBA, Premier League, La Liga, AFL, or IPL => Gene Conley | LeBron James, Michael Jordan
    Name a first-person shooter game => Marine Doom | Call of Duty, Pixel Gun 3D
    Name a protagonist from a book that sold at least 500,000 copies => Tom Swift | Harry Potter, Katniss Everdeen
    Name a term from astrology => Tuskless elephant | Ascendant, Retrograde
    Name a living reptile => Mary River turtle | Komodo dragon, Iguana
    Name a series with at least three movies => Up series | The Hunger Games, Harry Potter
    Name something from the human body that a living person can donate => Urine | Bone marrow, Liver
    Name a clothing retailer with stores in more than one country => Révillon Frères | Uniqlo, Zara
    Name a body of water that touches at least two countries => Bidasoa River | Red Sea, Black Sea
    Name a device a smartphone can do the job of => Act of Parliament clock | Calculator, Flashlight
    Name a person who has appeared on a banknote or coin => Spencer M. Clark | Abraham Lincoln, Elizabeth II
    Name a country ending in -ia => Saint Lucia | Tanzania, Micronesia
    Name a bone or joint in the human body => Patella cubiti | Femur, Tibia
    Name something used to do laundry => Endod | Laundry detergent, Washboard
    Name a pet supply => Pet translator | Pet food, Flea and tick treatment
    Name a surgery or procedure people get for cosmetic reasons => Tagliacozzi method | Rhinoplasty, Brazilian butt lift
    Name a part of a musical instrument => Lipstick pickup | Reed, String
    Name something a weather forecast predicts => Thunderstorm asthma | Humidity, Hail
    Name a move or pose in gymnastics, ballet, or yoga => Gargouillade | Downward dog, Pirouette
    Name a way to say thank you in any language => Kirimvose | Danke, Gracias
    Name a movie where the main character is a teenager => Gran Turismo | Spider-Man, The Perks of Being a Wallflower
    Name a city with more people than its country's capital => Hempstead | New York, Sydney
    Name a way to preserve food => Frog in milk | Salting, Drying
    Name a title for the head of a city, region, or country => Fishing admiral | Mayor, Prime minister
    Name a holiday that falls on a different date depending on the year => Programmers' Day | Easter, Thanksgiving
    Name a shoe brand => Karhu | ASICS, Skechers
    Name a country that shares a land border with exactly one or two other countries => Equatorial Guinea | Canada, Lesotho
    Name a website or app where you can list something for sale => BeatStars | Depop, Facebook Marketplace
    Name a military term for a group of soldiers => Forlorn hope | Platoon, Battalion
    Name a sports team whose logo contains blue => SC Paderborn | Chelsea, Toronto Blue Jays
    Name a superhero with no superpowers => Superbarrio Gómez | Batman, Daredevil
    Name an animal without legs (no fish or snakes) => Ocean quahog | Worm, Slug
    Name a supermarket chain => Clarence Saunders Sole Owner of My Name Stores | Aldi, Lidl
    Name a TV show that first aired between 2000 and 2009 => David Lynch's Weather Report | The Office, Breaking Bad
    Name a living animal native to a desert => Flic-flac spider | Scorpion, Fennec
    Name a piece of information printed on a receipt => Cakeage | Date, Cashier
    Name an artist featured on a song by Drake, Taylor Swift, Justin Bieber, or Bad Bunny => Paula Fernandes | Nicki Minaj, Ed Sheeran
    Name a city that isn't on an island and has a beach => Neum | Miami, Chicago
    Name a device with a one-word name ending in -meter or -scope => Cyanometer | Stethoscope, Telescope
    Name a country with the letter L in its name => Tuvalu | Lithuania, Latvia
    Name a bank where you can open a personal account => Hachijuni Nagano Bank | Chase, Wells Fargo
    Name a cookie, biscuit, or cracker brand => Crown Pilot | Oreo, Ritz
    Name a one-word sport that ends in -ball => Bladderball | Handball, Pickleball
    Name an actor from Friends, The Office, Stranger Things, Breaking Bad, or Game of Thrones => Wally Amos | Jennifer Aniston, Millie Bobby Brown
    Name someone who campaigned to lead a country that exists today => Benjamin Spock | Donald Trump, Kanye West
    Name a dinosaur or another animal from the age of the dinosaurs => Zuul | Tyrannosaurus rex, Stegosaurus
    Name a type of coffee or tea => Black Ivory coffee | Chai, Earl Grey
    Name a city or town that starts with the letter M => Much Wenlock | Manchester, Mumbai
    Name a villain from a Disney, Pixar, DreamWorks or Illumination movie => Queen Victoria | Cruella de Vil, Jafar
    Name a musical instrument you have to blow into to play => Bazooka | Flute, Harmonica
    Name a board or tabletop game that doesn't use dice => Mindflex | Uno, Sorry!
    Name an official currency of a country in Europe or Asia => Bosnian convertible mark | Japanese yen, Indian rupee
    Name an ice cream or frozen yogurt brand => Frusen Glädjé | Ben & Jerry's, Häagen-Dazs
    Name a type of bread or flatbread => Salt-rising bread | Naan, Sourdough
    Name a country whose name is two words long => Solomon Islands | New Zealand, Dominican Republic
    Name a fictional prince or princess => Captain Nemo | Prince Charming, Princess Fiona
    Name a type of glue or tape => Birch tar | Gorilla Glue, White glue
    Name a type of whale, penguin, or seal => Odobenocetops | Sperm whale, Orca
    Name an empire or ruling dynasty from history => House of Reuss | Roman Empire, Ming dynasty
    Name a video game published by Nintendo => Uniracers | Super Mario Bros., The Legend of Zelda
    Name something that comes in pairs => Ruth-Aaron pairs | Socks, Twins
    Name a TV show that has a movie based on it => The Quatermass Experiment | The Simpsons, Breaking Bad
    Name a city in China or Russia => Dubna | Moscow, Beijing
    Name a procedure you can get at the dentist => Waterloo teeth | Root canal, Filling
    Name a brand of headphones or earbuds => Baldwin | Beats, Sony
    Name an area of law a lawyer can specialize in => Heart balm torts | Family law, Criminal law
    Name an app with at least 100,000 ratings on the App Store => Wooden Fish | Grindr, Block Blast!
    """

    struct Example { let prompt: String; let krillion: String; let common: String; let key: Set<String> }

    static func parse(_ text: String) -> [Example] {
        text.split(separator: "\n").compactMap { line in
            let parts = line.components(separatedBy: " => ")
            guard parts.count == 2 else { return nil }
            let rhs = parts[1].components(separatedBy: " | ")
            let p = parts[0].trimmingCharacters(in: .whitespaces)
            let k = rhs[0].trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty, !k.isEmpty else { return nil }
            return Example(prompt: p, krillion: k, common: rhs.count > 1 ? rhs[1] : "", key: Text2.contentKey(p))
        }
    }

    /// Krillions you record from the menu ("Record a Krillion…"), same line format as `raw`.
    static let userURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("KrillionHunter", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.txt")
    }()
    static let builtIn = parse(raw)
    static var recorded: [Example] = parse((try? String(contentsOf: userURL, encoding: .utf8)) ?? "")
    static var all: [Example] {
        var seen = Set<String>()
        return (recorded.reversed() + builtIn).filter { seen.insert($0.prompt.lowercased()).inserted }
    }

    static func record(prompt: String, krillion: String, common: String) {
        func clean(_ s: String) -> String {
            Text2.oneLine(s).replacingOccurrences(of: "=>", with: "→").replacingOccurrences(of: "|", with: "/")
                .trimmingCharacters(in: .whitespaces)
        }
        let line = "\(clean(prompt)) => \(clean(krillion))" + (clean(common).isEmpty ? "" : " | \(clean(common))") + "\n"
        if let h = try? FileHandle(forWritingTo: userURL) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Data(line.utf8).write(to: userURL) }
        recorded = parse((try? String(contentsOf: userURL, encoding: .utf8)) ?? "")
    }

    /// A spread of open and closed categories, always shown.
    static let core = ["Patella cubiti", "Mambabatok", "Act of Parliament clock", "Bartitsu", "Frog in milk",
                       "Tuvalu", "Saint Lucia", "Solomon Islands", "Bosnian convertible mark", "Karhu", "Dubna", "Bazooka",
                       "Queen Victoria", "Urine", "Benjamin Spock", "Captain Nemo"]

    /// The past prompts most like this one, plus the core spread. `holdOut` hides one prompt's own
    /// Krillion (the backtest uses it so a past prompt can't see its own answer).
    static func examples(for text: String, similar: Int = 8, holdOut: String? = nil) -> String {
        let k = Text2.contentKey(text)
        let pool = all.filter { $0.prompt != holdOut }
        let near = pool.map { ($0, Text2.jaccard($0.key, k)) }.filter { $0.1 > 0 }
            .sorted { $0.1 > $1.1 }.prefix(similar).map(\.0)
        var seen = Set<String>(), picked: [Example] = []
        for e in near + pool.filter({ core.contains($0.krillion) }) where seen.insert(e.krillion).inserted { picked.append(e) }
        return "Past Krillions (prompt → Krillion; answers most players gave, which scored low):\n"
            + picked.map { "- \($0.prompt) → \($0.krillion)" + ($0.common.isEmpty ? "" : " (not: \($0.common))") }
                .joined(separator: "\n")
    }
}

/// Loose "is this the same answer?" check: ignores case, accents, punctuation, plurals and "the",
/// and accepts a shorter name that covers at least half of a longer one (Zuul ~ Zuul crurivastator).
enum KrillionMatch {
    static func norm(_ s: String) -> [String] {
        let skip: Set<String> = ["the", "a", "an", "and"]
        return Text2.tokens(s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil))
            .filter { !skip.contains($0) }
            .map { w in
                if w == "st" { return "saint" }
                return w.count > 3 && w.hasSuffix("s") && !w.hasSuffix("ss") ? String(w.dropLast()) : w
            }
    }
    static func same(_ a: String, _ b: String) -> Bool {
        let x = norm(a), y = norm(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y || x.joined() == y.joined() { return true }
        let (s, l) = x.count <= y.count ? (x, y) : (y, x)
        return Set(s).isSubset(of: Set(l)) && s.count * 2 >= l.count && s.joined().count >= 4
    }
    static func hit(_ c: Candidate, _ krillion: String) -> Bool {
        same(c.answer, krillion) || (c.wiki.map { same($0, krillion) } ?? false)
    }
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
    You help with Krillion, a category-naming game. Every answer must genuinely satisfy the prompt and be \
    the kind of entry found in standard reference lists (dictionaries, encyclopedias, Wikipedia lists). \
    Output only the requested lines: no numbering, no commentary, no code fences.
    """

    /// One of several requests run in parallel; each writes a short, separate slice of the answer list.
    struct Shard { let input: String; let model: String; let backup: String?; let tier: Int }

    private static func source(_ screenText: String?, _ typed: String?) -> String {
        if let t = screenText {
            return """
            Text read from the player's screen by OCR (may include game UI or OCR errors; \
            the game prompt is the category or question to answer):
            <<<
            \(t)
            >>>
            If there is no game prompt in that text, output only the line: P|null
            """
        }
        return "Game prompt: \"\(typed ?? "")\""
    }

    /// Which request (band) an answer came from. Stored as `Candidate.tier`.
    enum Band: Int { case gem = 0, twist, deep, known, obvious }

    /// Daily dive: five parallel requests, one per band. Output is short pipe-separated lines
    /// (about half the tokens of JSON), so each request finishes in a few seconds.
    /// `exclude` lists answers already shown (for "More"); `holdOut` hides one past prompt from the
    /// examples (for the backtest).
    static func dailyShards(screenText: String?, typed: String?, model: String,
                            exclude: [String] = [], holdOut: String? = nil) -> [Shard] {
        let bands: [(Band, String)] = [
            (.gem, "List up to 10 answers that could be the Krillion: real, listable entries with familiarity 1-5 that only a handful of players would type, ideally with a fun or surprising story, like the past Krillions above. In a small closed set (under 40 valid answers), list the rarest third of the set instead."),
            (.twist, "List up to 10 \"wait, that counts?\" answers: real things, often well known in another context, that genuinely satisfy the prompt through a surprising fact, so almost no player thinks to type them here (like Queen Victoria for a Disney villain, Bazooka for an instrument you blow into, Urine for something a living person can donate, Benjamin Spock for someone who campaigned to lead a country, Gran Turismo for a movie with a teenage main character). Their familiarity is low because it is about this prompt, not about the thing itself. In a small closed set, list the members with the most surprising reason to count instead."),
            (.deep, "List up to 10 deep cuts with familiarity 5-15 that aren't the stock 'obscure' answer. In a small closed set, list the next-rarest third instead."),
            (.known, "List up to 10 answers with familiarity 15-45: known but not obvious. In a small closed set, list the rest except the most obvious few."),
            (.obvious, "List the 8 most obvious answers, with honest familiarity."),
        ]
        let head = """
        \(source(screenText, typed))

        Goal: predict this prompt's "Krillion", the single hidden-gem answer worth the most points. How it is chosen:
        - Rarity is how seldom players give that answer for this prompt. Answer sets are aggregated from datasets, so it is a standard, listable entry.
        - Not rarity alone: it is picked for fun, "the answer that's most satisfying to land on", and at least a few players do get it.
        - Not "too clever": not the go-to "obscure" pick trivia fans always reach for.

        \(KrillionHistory.examples(for: screenText ?? typed ?? "", holdOut: holdOut))
        Patterns: in open categories the Krillion is often a real deep cut with a quirky story (Patella cubiti, Mambabatok, Act of Parliament clock), \
        or a well-known thing that surprisingly fits (Queen Victoria, Bazooka, Urine, Captain Nemo). \
        In small closed sets (countries, currencies) it is the valid member people forget or rarely write about (Tuvalu, Saint Lucia, Solomon Islands).
        """
        let format = """
        First line: P|<the game prompt, cleaned up>|<rough count of valid answers in the full set>
        Then one answer per line, nothing else:
        <answer as a player would type it>|<exact English Wikipedia title, = if same as the answer, - if none>|<familiarity 1-100: share of players who would think to type this for this prompt>|<fun 1-10: how satisfying to land on>|<surprise 1-10: how surprising it is that this counts>|<confidence 1-10 it's valid and in a standard list>
        Add |tc at the end of a line if it's the stock "obscure" answer trivia fans always reach for.
        """
        var avoid = ""
        if !exclude.isEmpty {
            avoid = "\nAlready found, so don't repeat these or variants of them; find different ones, further afield: "
                + exclude.prefix(150).joined(separator: "; ") + "\n"
        }
        // The two bands most likely to hold the Krillion get the chosen model; the rest stay fast.
        let mid = model == "opus" ? "sonnet" : model
        return bands.map { band, ask in
            let m: String, backup: String?
            switch band {
            case .gem, .twist: m = model; backup = nil
            case .deep, .known: m = mid; backup = nil
            case .obvious: m = "haiku"; backup = "sonnet"
            }
            return Shard(input: "\(head)\n\nYour part (other requests cover the other bands, so skip answers outside yours): \(ask)\n\(avoid)\(format)",
                         model: m, backup: backup, tier: band.rawValue)
        }
    }

    /// Puffer Party: three parallel requests. The first is tiny, so the first safe answers show in about a second.
    static func partyShards(screenText: String, model: String) -> [Shard] {
        let parts = [
            "List the 12 most common answers, most common first.",
            "List 30 more answers that are certain to be accepted but are not among the dozen most common.",
            "List 25 rare answers that are still certain to be in a standard list, rarest first.",
        ]
        let head = """
        \(source(screenText, nil))

        This is Puffer Party, a fast multiplayer round: the player must type a valid answer within seconds. \
        The screen may state a rule for what passes (e.g. "any answer passes the puffer"); follow it.
        First line: P|<the game prompt, cleaned up>|<goal from the stated rule: any, rare or common; any if none>
        Then one answer per line, nothing else: <answer, short and easy to type>|<confidence 1-10 it's accepted>
        No duplicates, no spelling variants of the same answer.
        """
        let backup = model == "haiku" ? "sonnet" : "haiku"
        return parts.enumerated().map { i, part in
            Shard(input: "\(head)\nYour part (other requests cover the rest): \(part)", model: model, backup: backup, tier: i)
        }
    }

    /// Turns one output line into a prompt line or an answer.
    /// Daily: a|wiki|f|fun|s|c[|tc] (older lists: a|wiki|f|fun|c[|tc]). Party: a|c.
    static func parseLine(_ raw: String) -> (prompt: String?, extra: String?, isPrompt: Bool, item: [String: Any]?) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        let f = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard f.count >= 2 else { return (nil, nil, false, nil) }
        if f[0] == "P" {
            let p = f[1].isEmpty || f[1].lowercased() == "null" ? nil : f[1]
            return (p, f.count > 2 ? f[2] : nil, true, nil)
        }
        let a = f[0]
        guard !a.isEmpty, a.count <= 80 else { return (nil, nil, false, nil) }
        var o: [String: Any] = ["a": a]
        if f.count >= 5 {
            let withSurprise = f.count >= 6 && Int(f[5]) != nil
            o["w"] = f[1] == "=" ? a : (f[1] == "-" ? nil : f[1])
            if let v = Int(f[2]) { o["f"] = v }
            if let v = Int(f[3]) { o["fun"] = v }
            if withSurprise, let v = Int(f[4]) { o["s"] = v }
            if let v = Int(f[withSurprise ? 5 : 4]) { o["c"] = v }
            let rest = withSurprise ? 6 : 5
            o["tc"] = f.count > rest && f[rest].lowercased().contains("tc")
        } else if let v = Int(f[1]) {
            o["c"] = v
        }
        return (nil, nil, false, o)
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
            func handle(_ line: String) {
                let r = parseLine(line)
                if r.isPrompt {
                    DispatchQueue.main.async { onPrompt(r.prompt, r.extra) }
                } else if let o = r.item {
                    DispatchQueue.main.async { onItem(o) }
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
                            while let nl = textBuf.firstIndex(of: "\n") {
                                handle(String(textBuf[..<nl]))
                                textBuf.removeSubrange(...nl)
                            }
                        }
                    case "result":
                        if ev["is_error"] as? Bool == true { resultError = (ev["result"] as? String) ?? "unknown error" }
                    default: break
                    }
                }
            }
            if !textBuf.isEmpty { handle(textBuf) }   // last line may have no newline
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

    /// Runs every shard at once (each hedged as in `hedgedStream`) and merges what they stream.
    /// Wall time is the slowest shard's, not the sum. Items carry their shard's tier.
    static func fanOut(_ shards: [Shard],
                       onPrompt: @escaping (_ prompt: String?, _ extra: String?) -> Void,
                       onItem: @escaping ([String: Any]) -> Void,
                       onFirstText: @escaping () -> Void,
                       onDone: @escaping (Error?) -> Void) -> RunGroup {
        let g = RunGroup()
        var promptSeen = false, textSeen = false, remaining = shards.count, anyOK = false
        var firstError: Error?
        for s in shards {
            g.members.append(hedgedStream(s.input, model: s.model, backupModel: s.backup,
                onPrompt: { p, x in
                    guard !promptSeen else { return }
                    promptSeen = true
                    onPrompt(p, x)
                },
                onItem: { o in var o = o; o["tier"] = s.tier; onItem(o) },
                onFirstText: { if !textSeen { textSeen = true; onFirstText() } },
                onDone: { e in
                    if let e { firstError = firstError ?? e } else { anyOK = true }
                    remaining -= 1
                    if remaining == 0 { onDone(anyOK ? nil : firstError) }
                }))
        }
        return g
    }
}

/// The parallel requests behind one answer list.
final class RunGroup {
    var members: [HedgedRun] = []
    var hedged: Bool { members.contains { $0.hedged } }
    func cancel() { members.forEach { $0.cancel() } }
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

    /// Page views come back for only some titles per call; follow `continue` until every title has them.
    private static func fetch(_ chunk: [String]) async -> [String: Int] {
        var finalOf: [String: String] = [:]
        for c in chunk { finalOf[c] = c }
        var views: [String: Int] = [:]
        var cont: [String: String] = [:]
        for _ in 0..<8 {
            var comps = URLComponents(string: "https://en.wikipedia.org/w/api.php")!
            comps.queryItems = [
                .init(name: "action", value: "query"), .init(name: "prop", value: "pageviews"),
                .init(name: "pvipdays", value: "30"), .init(name: "redirects", value: "1"),
                .init(name: "format", value: "json"), .init(name: "formatversion", value: "2"),
                .init(name: "titles", value: chunk.joined(separator: "|")),
            ] + cont.map { URLQueryItem(name: $0.key, value: $0.value) }
            var req = URLRequest(url: comps.url!)
            req.setValue("KrillionHunter/1.0 (personal desktop app)", forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 6
            guard let (data, _) = try? await URLSession.shared.data(for: req),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let query = root["query"] as? [String: Any] else { break }
            for key in ["normalized", "redirects"] {
                for m in (query[key] as? [[String: Any]]) ?? [] {
                    if let from = m["from"] as? String, let to = m["to"] as? String {
                        for (orig, cur) in finalOf where cur == from { finalOf[orig] = to }
                    }
                }
            }
            for page in (query["pages"] as? [[String: Any]]) ?? [] {
                guard let title = page["title"] as? String, page["missing"] == nil,
                      let pv = page["pageviews"] as? [String: Any] else { continue }
                views[title] = pv.values.compactMap { $0 as? Int }.reduce(0, +)
            }
            guard let next = root["continue"] as? [String: String] else { break }
            cont = next
        }
        var result: [String: Int] = [:]
        for (orig, final) in finalOf { if let v = views[final] { result[orig] = v } }
        return result
    }
}

// MARK: - Krillion scoring

enum Ranker {
    /// The knobs of the score. Defaults come from `tools/backtest score --tune` on the past Krillions.
    struct Weights: Codable, CustomStringConvertible {
        var peak = 20.0         // familiarity (0-100) where the Krillion usually sits
        var width = 20.0        // how fast the score falls off above the peak
        var lowStretch = 3.0    // how much slower it falls off below the peak (rarer than the peak)
        var viewWeight = 0.4    // share of familiarity taken from Wikipedia views instead of Claude's guess
        var fun = 0.06
        var surprise = 0.0      // the backtest found no gain from Claude's surprise score; kept as a knob
        var twistBoost = 1.0    // extra weight for answers from the "wait, that counts?" band
        var tooClever = 0.55
        var noWiki = 1.0        // multiplier when there's no Wikipedia page (many past Krillions have none)
        var description: String {
            String(format: "peak %.0f width %.0f low×%.0f views %.2f fun %.2f surprise %.2f twist×%.2f tc×%.2f noWiki×%.2f",
                   peak, width, lowStretch, viewWeight, fun, surprise, twistBoost, tooClever, noWiki)
        }
    }
    static let weights = Weights()

    /// 0 = no player would type it here, 100 = everyone does. Blends Claude's guess with Wikipedia
    /// views on an absolute scale (100 views/30d → 0, 1M views/30d → 100). Views say how well known
    /// the thing is, not how often it's given for this prompt, so they get a smaller share.
    static func familiarity(_ c: Candidate, _ w: Weights) -> Double {
        let fam = Double(c.familiarity)
        guard let v = c.pageviews, w.viewWeight > 0 else { return fam }
        let viewFam = max(0, min(100, (log10(Double(v) + 1) - 2) * 25))
        return (1 - w.viewWeight) * fam + w.viewWeight * viewFam
    }

    /// Past Krillions sit at a sweet spot, not at the very rarest end: rare for the prompt, but some
    /// are famous things that surprisingly fit (Queen Victoria, Bazooka). In a small closed set the
    /// rarest member wins, so there the score only falls as answers get more common.
    static func krillion(_ items: [Candidate], setSize: Int?, weights w: Weights = weights) -> [Candidate] {
        let closed = (setSize ?? 1000) <= 60
        let valid = items.filter { $0.confidence >= 6 }
        return (valid.isEmpty ? items : valid).map { c in
            var c = c
            let f = familiarity(c, w)
            let d = f - (closed ? 0 : w.peak)
            let shape = exp(-pow(d >= 0 ? d / w.width : d / (w.width * w.lowStretch), 2))
            c.score = 100 * shape
                * (0.6 + w.fun * Double(c.fun))
                * (0.6 + w.surprise * Double(c.surprise ?? 5))
                * (c.confidence >= 8 ? 1 : 0.75)
                * (c.tooClever ? w.tooClever : 1)
                * (c.wiki == nil ? w.noWiki : 1)
                * (c.tier == ClaudeCode.Band.twist.rawValue ? w.twistBoost : 1)
                * (c.tier == ClaudeCode.Band.obvious.rawValue ? 0.85 : 1)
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
    private static var pageRefs: [EventHotKeyRef] = []
    private static let sig = OSType(0x4B524C4E) // 'KRLN'

    static let scanDaily: UInt32 = 1, setDailyBox: UInt32 = 2, toggleParty: UInt32 = 3, setPartyBox: UInt32 = 4
    static let escapeID: UInt32 = 100
    static let nextPageID: UInt32 = 101, prevPageID: UInt32 = 102, moreID: UInt32 = 103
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
        disablePaging()
    }

    /// Daily mode only: Tab / ⇧Tab flip through pages of 10 answers, ⌘R asks for more answers.
    static func enablePaging() {
        guard pageRefs.isEmpty else { return }
        for (key, mods, id) in [(kVK_Tab, 0, nextPageID), (kVK_Tab, shiftKey, prevPageID), (kVK_ANSI_R, cmdKey, moreID)] {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: sig, id: id),
                                             GetApplicationEventTarget(), 0, &ref)
            if status == noErr, let ref { pageRefs.append(ref) }
            else { DebugLog.write("hotkey key=\(key) id=\(id) not registered: status \(status)") }
        }
    }

    static func disablePaging() {
        pageRefs.forEach { UnregisterEventHotKey($0) }
        pageRefs.removeAll()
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
    @Published var page = 0                // daily: which 10 answers the number keys point at
    @Published var round = 0               // daily: how many times "More" has added answers

    @Published var dailyModel = UserDefaults.standard.string(forKey: "dailyModel") ?? "sonnet" {
        didSet { UserDefaults.standard.set(dailyModel, forKey: "dailyModel") }
    }
    @Published var partyModel = UserDefaults.standard.string(forKey: "partyModel") ?? "haiku" {
        didSet { UserDefaults.standard.set(partyModel, forKey: "partyModel") }
    }
    @Published var pressReturn = UserDefaults.standard.object(forKey: "pressReturn") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pressReturn, forKey: "pressReturn") }
    }

    private var run: RunGroup?
    private var setSize: Int?                        // daily: Claude's estimate of how many valid answers exist
    private var views: [String: Int] = [:]           // daily: Wikipedia views fetched while answers stream in
    private var viewsPending: [String] = []
    private var viewTasks: [Task<Void, Never>] = []
    private var incoming: [Candidate] = []           // daily "More": new answers, merged when all have arrived
    private var lastCacheText = ""                   // daily: cache key of the list on screen
    private var generation = 0
    private var watcher: Task<Void, Never>?
    private var partyPromptTokens: Set<String> = []
    private var partyPromptText = ""
    private var confirmedTokens: Set<String> = []   // screen text of the prompt the current list belongs to
    private var t0 = Date(), tRead = 0.0, tFirst: Double?
    let selector = RegionSelector()

    /// Every answer in order. Party mode hides answers already said, so 1 is always fresh.
    var choices: [Candidate] { mode == .party ? results.filter { !used.contains($0.id) } : results }
    var canPick: Bool { mode == .party || ranked }
    var pageCount: Int { max(1, (results.count + 9) / 10) }
    /// What the number keys 1–9, 0 point at: in daily mode the current page of 10.
    var keyed: [Candidate] {
        mode == .party ? Array(choices.prefix(10)) : Array(results.dropFirst(page * 10).prefix(10))
    }

    func turnPage(_ delta: Int) {
        guard mode == .daily, ranked else { return }
        page = ((page + delta) % pageCount + pageCount) % pageCount
    }

    func pick(_ n: Int) {
        guard canPick else { return }
        let list = keyed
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
                startDaily(ClaudeCode.dailyShards(screenText: text, typed: nil, model: dailyModel), cacheText: text, gen: gen)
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
        startDaily(ClaudeCode.dailyShards(screenText: nil, typed: q, model: dailyModel), cacheText: q, gen: gen)
    }

    /// Asks for answers that aren't in the list yet, then re-ranks everything. Skips the cache.
    func moreDaily() {
        guard mode == .daily, ranked, !busy, !results.isEmpty else { return }
        let prompt = detectedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        run?.cancel()
        generation += 1
        round += 1
        busy = true; error = nil; tFirst = nil; t0 = Date(); tRead = 0
        let shards = ClaudeCode.dailyShards(screenText: nil, typed: prompt, model: dailyModel,
                                            exclude: results.map(\.answer))
        startDaily(shards, cacheText: lastCacheText, gen: generation, keep: results)
    }

    /// `keep`: the list already on screen ("More"). New answers are held back and merged at the end,
    /// so the numbers don't move while you're picking.
    private func startDaily(_ shards: [ClaudeCode.Shard], cacheText: String, gen: Int, keep: [Candidate]? = nil) {
        lastCacheText = cacheText
        let extending = keep != nil
        if !extending, let hit = AnswerCache.lookup(cacheText, .daily) {
            detectedPrompt = hit.prompt; results = hit.items; ranked = true; busy = false; status = ""
            page = 0; round = hit.items.compactMap(\.round).max() ?? 0
            timing = "from cache · read \(fmt(tRead)) · ⌘R for more"
            return
        }
        status = extending ? "Finding more…" : "Finding the Krillion…"
        if !extending { setSize = nil; views = [:]; round = 0; page = 0 }
        viewsPending = []; viewTasks = []; incoming = []
        var seen = Set((keep ?? []).map { Text2.tokens($0.answer).joined() })
        let thisRound = round
        run = ClaudeCode.fanOut(shards,
            onPrompt: { [weak self] p, extra in
                guard let self, gen == self.generation, !extending else { return }
                if let p { self.detectedPrompt = p } else { self.fail(HuntError.noText); self.run?.cancel() }
                self.setSize = extra.flatMap { Int($0.filter(\.isNumber)) }
            },
            onItem: { [weak self] o in
                guard let self, gen == self.generation else { return }
                var c = Candidate(o)
                c.round = thisRound
                guard seen.insert(Text2.tokens(c.answer).joined()).inserted else { return }
                if extending { self.incoming.append(c) } else { self.results.append(c) }
                if let w = c.wiki {                       // look up views in batches while the rest streams in
                    self.viewsPending.append(w)
                    if self.viewsPending.count >= 10 { self.flushViews(gen: gen) }
                }
            },
            onFirstText: { [weak self] in
                guard let self, gen == self.generation else { return }
                self.tFirst = Date().timeIntervalSince(self.t0)
            },
            onDone: { [weak self] err in
                guard let self, gen == self.generation else { return }
                if let err { self.error = err.localizedDescription }
                let fresh = extending ? self.incoming : self.results
                if fresh.isEmpty {
                    self.busy = false; self.status = ""
                    if extending, self.error == nil { self.error = "No new answers found." }
                    return
                }
                self.status = "Ranking…"
                self.flushViews(gen: gen)
                let tasks = self.viewTasks
                Task { @MainActor [weak self] in
                    for t in tasks { await t.value }
                    guard let self else { return }
                    self.finishDaily(gen: gen, cacheText: cacheText, cands: (keep ?? []) + (extending ? self.incoming : self.results),
                                     added: extending ? fresh.count : nil)
                }
            })
    }

    private func flushViews(gen: Int) {
        let titles = viewsPending; viewsPending = []
        guard !titles.isEmpty else { return }
        viewTasks.append(Task { @MainActor [weak self] in
            let got = await Wikipedia.pageviews(for: titles)
            guard let self, gen == self.generation else { return }
            self.views.merge(got) { a, _ in a }
        })
    }

    private func finishDaily(gen: Int, cacheText: String, cands: [Candidate], added: Int?) {
        guard gen == generation else { return }
        var cands = cands
        for i in cands.indices { if let w = cands[i].wiki, let v = views[w] { cands[i].pageviews = v } }
        withAnimation(.easeInOut(duration: 0.2)) { results = Ranker.krillion(cands, setSize: setSize) }
        ranked = true; busy = false; status = ""; page = 0
        let ready = "ready \(fmt(Date().timeIntervalSince(t0)))"
        if let added {
            timing = "+\(added) new · \(ready)"
        } else {
            timing = "read \(fmt(tRead)) · first \(fmt(tFirst)) · \(ready)"
        }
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
        var perTier: [Int: Int] = [:]
        run = ClaudeCode.fanOut(ClaudeCode.partyShards(screenText: text, model: partyModel),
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
                // Order: common shard first (rare shard first when the rule asks for rare answers),
                // each shard's own order within it. The first shard is small, so it lands first anyway.
                let tier = c.tier ?? 0
                let idx = perTier[tier, default: 0]; perTier[tier] = idx + 1
                let rank = self.goal == "rare" ? 2 - tier : tier
                c.score = Double(1000 * (3 - rank) - idx)
                self.results.append(c)
                self.results.sort { $0.score > $1.score }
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
        page = 0; round = 0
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
        if Hunter.shared.mode == .daily { HotKeys.enablePaging() } else { HotKeys.disablePaging() }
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
            let list = hunter.canPick ? hunter.keyed : Array(hunter.results.prefix(20))
            if !list.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(Array(list.enumerated()), id: \.element.id) { i, c in chip(i + 1, c) }
                }
                HStack(spacing: 4) {
                    if party {
                        Text("\(hunter.used.count) said · 1 = safest unused · Esc stops party")
                    } else if hunter.ranked {
                        Text(hunter.page == 0 ? "1 = most likely · 1–0 types\(hunter.pressReturn ? " & submits" : "")"
                                              : "answers \(hunter.page * 10 + 1)–\(hunter.page * 10 + list.count)")
                        Text("· Tab page \(hunter.page + 1)/\(hunter.pageCount) · ⌘R more · Esc hide")
                        Button("More") { hunter.moreDaily() }
                            .buttonStyle(.link).font(.caption2).disabled(hunter.busy)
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
        let hot = numbered && n <= 3 && (party || hunter.page == 0)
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
                if !party, hunter.round > 0, c.round == hunter.round {
                    Circle().fill(Color.pink).frame(width: 5, height: 5).help("new from More")
                }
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
        if let x = c.surprise { s += " · surprise \(x)/10" }
        if c.tier == ClaudeCode.Band.twist.rawValue { s += " · twist" }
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
                        Text("Best (Opus)").tag("opus")
                        Text("Smarter (Sonnet)").tag("sonnet")
                        Text("Fastest (Haiku)").tag("haiku")
                    }
                    Picker("Party model", selection: $hunter.partyModel) {
                        Text("Fastest (Haiku)").tag("haiku")
                        Text("Smarter (Sonnet)").tag("sonnet")
                    }
                    Toggle("Press Return after typing", isOn: $hunter.pressReturn)
                    Divider()
                    Button("Record a Krillion…") { RecordKrillion.ask(hunter) }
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
            if hunter.mode == .daily, hunter.ranked, !hunter.results.isEmpty {
                HStack {
                    Button("More answers  ⌘R") { hunter.moreDaily() }.disabled(hunter.busy)
                    Spacer()
                    Button("Record the Krillion…") { RecordKrillion.ask(hunter) }
                }
            }
            if !hunter.timing.isEmpty { Text(hunter.timing).font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(12)
        .frame(width: 380)
    }
}

// MARK: - Recording real Krillions

@MainActor
enum RecordKrillion {
    /// Asks for a prompt's real Krillion and saves it to history.txt, so later hunts (and the
    /// backtest) learn from it. Says where it was in the current list, if this is the same prompt.
    static func ask(_ hunter: Hunter) {
        let alert = NSAlert()
        alert.messageText = "Record a Krillion"
        alert.informativeText = "Saved to your Krillion history, so future hunts learn from it."
        func field(_ value: String, _ placeholder: String) -> NSTextField {
            let f = NSTextField(string: value)
            f.placeholderString = placeholder
            f.frame = NSRect(x: 0, y: 0, width: 340, height: 24)
            return f
        }
        let prompt = field(hunter.mode == .daily ? hunter.detectedPrompt : "", "Prompt, e.g. Name a shoe brand")
        let krillion = field("", "The Krillion, e.g. Karhu")
        let common = field("", "Most common answers (optional), e.g. Nike, Adidas")
        let stack = NSStackView(views: [prompt, krillion, common])
        stack.orientation = .vertical; stack.spacing = 8
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: 88)
        alert.accessoryView = stack
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = krillion
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let p = prompt.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let k = krillion.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty, !k.isEmpty else { return }
        KrillionHistory.record(prompt: p, krillion: k, common: common.stringValue)

        var note = "Saved."
        if hunter.mode == .daily, Text2.jaccard(Text2.contentKey(p), Text2.contentKey(hunter.detectedPrompt)) >= 0.8 {
            if let i = hunter.results.firstIndex(where: { KrillionMatch.hit($0, k) }) {
                note = "Saved. It was #\(i + 1) in the list."
            } else {
                note = "Saved. It wasn't in the list (\(hunter.results.count) answers)."
            }
        }
        DebugLog.write("recorded Krillion: \(p) => \(k) · \(note)")
        let done = NSAlert()
        done.messageText = note
        done.runModal()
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
                case HotKeys.nextPageID: h.turnPage(1)
                case HotKeys.prevPageID: h.turnPage(-1)
                case HotKeys.moreID: h.moreDaily()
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
