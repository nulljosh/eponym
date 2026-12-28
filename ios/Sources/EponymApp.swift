import AVFoundation
import Combine
import SwiftUI

#if !ACTION_EXTENSION
@main
struct EponymApp: App {
    init() {
        RootSans.register()
        // Room for every page looked up, which is what lets them open offline (Wiktionary.load).
        URLCache.shared = URLCache(memoryCapacity: 8 << 20, diskCapacity: 200 << 20, directory: nil)
#if os(macOS)
        NSApplication.shared.servicesProvider = LookUpService.shared
#endif
    }

    var body: some Scene {
        WindowGroup { RootView() }
#if os(macOS)
            .defaultSize(width: 1100, height: 760)
#endif
    }
}
#endif

/// The whole app in one view, shared by the app window and the share sheet action.
struct RootView: View {
    @StateObject private var settings = Settings()

    var body: some View {
        ContentView()
            .font(.root(.body))
            .environmentObject(settings)
            // Driving locale and layout direction from the in-app choice rather than from
            // the system means picking Arabic mirrors the whole interface even on a device
            // set to English, otherwise the picker would change only the words.
            .environment(\.locale, Locale(identifier: settings.uiLanguage))
            .environment(\.layoutDirection, settings.isRightToLeft ? .rightToLeft : .leftToRight)
    }
}

// MARK: - Language settings

/// Interface and word language, persisted across launches.
///
/// Strings resolve through `Catalog` rather than `NSLocalizedString` so that the in-app picker
/// is authoritative: bundle localization can only follow the system language, and a reader who
/// wants a Spanish interface on an English device is exactly the case this app is adding.
final class Settings: ObservableObject {
    private static let uiKey = "wordroot.uiLanguage"
    private static let wordKey = "wordroot.wordLanguage"

    @Published var uiLanguage: String { didSet { UserDefaults.standard.set(uiLanguage, forKey: Self.uiKey) } }
    @Published var wordLanguage: String { didSet { UserDefaults.standard.set(wordLanguage, forKey: Self.wordKey) } }

    init() {
        let defaults = UserDefaults.standard
        let ui = Self.resolve(defaults.string(forKey: Self.uiKey)) ?? Self.systemLanguage()
        uiLanguage = ui
        let stored = defaults.string(forKey: Self.wordKey)
        wordLanguage = Catalog.wordLanguages.first { $0.code == stored }?.code
            ?? Self.defaultWordLanguage(for: ui)
    }

    var isRightToLeft: Bool {
        Catalog.uiLanguages.first { $0.code == uiLanguage }?.isRightToLeft ?? false
    }

    var word: WordLanguage {
        Catalog.wordLanguages.first { $0.code == wordLanguage } ?? Catalog.wordLanguages[0]
    }

    /// Translate `key`, substituting `{name}` placeholders.
    func t(_ key: String, _ vars: [String: String] = [:]) -> String {
        let table = Catalog.tables[uiLanguage] ?? Catalog.tables["en"]
        var s = table?[key] ?? Catalog.tables["en"]?[key] ?? key
        for (name, value) in vars { s = s.replacingOccurrences(of: "{\(name)}", with: value) }
        return s
    }

    /// Localized name for a language code out of a Wiktionary etymology template.
    /// Hand translations first, then the system's own CLDR data, then English, then the raw code.
    func languageName(_ code: String) -> String {
        if Catalog.tables["en"]?["lang.\(code)"] != nil { return t("lang.\(code)") }
        if let localized = Locale(identifier: uiLanguage).localizedString(forLanguageCode: code),
           localized != code {
            return localized
        }
        return Catalog.ancestorLanguages[code] ?? code
    }

    /// Match a stored or system tag to a shipped locale: exact, then progressively shorter,
    /// with every Chinese variant landing on the one script we ship.
    static func resolve(_ tag: String?) -> String? {
        guard var tag = tag?.replacingOccurrences(of: "_", with: "-"), !tag.isEmpty else { return nil }
        if tag.lowercased() == "zh" || tag.lowercased().hasPrefix("zh-") {
            return Catalog.uiLanguages.contains { $0.code == "zh-Hans" } ? "zh-Hans" : nil
        }
        while !tag.isEmpty {
            if let hit = Catalog.uiLanguages.first(where: { $0.code.caseInsensitiveCompare(tag) == .orderedSame }) {
                return hit.code
            }
            guard let cut = tag.lastIndex(of: "-") else { break }
            tag = String(tag[..<cut])
        }
        return nil
    }

    static func systemLanguage() -> String {
        Locale.preferredLanguages.lazy.compactMap { resolve($0) }.first ?? "en"
    }

    /// Look words up in the interface language when we have a dictionary for it.
    static func defaultWordLanguage(for ui: String) -> String {
        let base = ui.split(separator: "-").first.map(String.init) ?? ui  // zh-Hans -> zh
        return Catalog.wordLanguages.contains { $0.code == base } ? base : "en"
    }
}

// MARK: - Model

struct Def: Identifiable {
    let id: String
    let n: Int
    let text: String
}

struct DefGroup: Identifiable {
    let id = UUID()
    let pos: String
    let defs: [String]

    // ponytail: rows need ids unique across sections, not just within one —
    // on macOS a bare offset id makes every section render the first one's rows.
    var items: [Def] {
        defs.enumerated().map { Def(id: "\(id)-\($0.offset)", n: $0.offset + 1, text: $0.element) }
    }
}

struct ChainLink: Identifiable {
    let id = UUID()
    let rel: String
    let langCode: String
    let ancestor: String
}

/// Definitions and the Wiktionary edition that wrote them — which is what decides the
/// language the prose is in.
struct Definitions {
    let edition: String
    let groups: [DefGroup]
}

struct Entry {
    let word: String
    let definitions: Definitions?
    let chain: [ChainLink]
    let photoURL: URL?
    var ipa: String? = nil
    var rootQuery: String? = nil
}

// MARK: - Wiktionary

enum Wiktionary {
    /// Etymology always comes from the English Wiktionary, whatever the interface language is:
    /// it carries entries for thousands of languages under one consistent set of etymology
    /// templates, whereas each other edition uses its own incompatible markup. The word
    /// language selects which `==Language==` section of the page to read.
    static let host = "https://en.wiktionary.org"

    /// The edition whose definitions would be in the reader's own language. As of 2026-08-27
    /// only en.wiktionary serves the REST definition endpoint — fr/es/de all answer 501 — so
    /// this names the edition we link out to, not one we fetch.
    /// ponytail: definitions always come from English; ask the reader's own edition first again
    /// if Wikimedia ever enables the endpoint beyond en.
    static func readerEdition(for uiLanguage: String) -> String {
        uiLanguage.split(separator: "-").first.map(String.init) ?? uiLanguage
    }

    // Only the three ancestry relations — pipeline/parse.py also collects `cog` and `root`,
    // which are deliberately left out here: cognates are siblings, not links in a chain.
    static let rels = ["inh": "rel.inherited", "der": "rel.derived", "bor": "rel.borrowed"]

    // Wikimedia's UA policy allows throttling or 403ing generic agents.
    /// The network first; with no connection, whatever the cache kept from an earlier lookup,
    /// so every word you have looked up opens offline.
    static func load(_ url: URL) async throws -> (Data, URLResponse) {
        do {
            return try await URLSession.shared.data(for: request(url))
        } catch let error as URLError where offline.contains(error.code) {
            var cached = request(url)
            cached.cachePolicy = .returnCacheDataDontLoad
            return try await URLSession.shared.data(for: cached)
        }
    }
    private static let offline: Set<URLError.Code> = [.notConnectedToInternet, .networkConnectionLost, .timedOut,
                                                       .cannotFindHost, .cannotConnectToHost, .dataNotAllowed]

    static func request(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("eponym/2.2 (https://eponym.jaybulb.com; info@jaybulb.com)", forHTTPHeaderField: "User-Agent")
        return r
    }

    static func stripTags(_ s: String) -> String {
        let noStyleScript = s.replacingOccurrences(
            of: "(?s)<(style|script|ol|ul)\\b[^>]*>.*?</\\1>", with: "", options: [.regularExpression, .caseInsensitive])  // nested sub-senses also come as their own senses
        // Removed tags leave doubled spaces and a space before punctuation ("A sailor .").
        return noStyleScript.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: " ([.,;:!?)])", with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Definitions are prose, so the edition decides what language the reader gets — but only
    /// the English edition serves this endpoint, so English is what everyone gets. The response
    /// is keyed by language section, which is what makes the word-language picker mean anything.
    static func definitions(_ word: String, language: String) async -> Definitions? {
        let edition = "en"
        let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? word
        guard let url = URL(string: "https://\(edition).wiktionary.org/api/rest_v1/page/definition/\(encoded)")
        else { return nil }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await load(url)
        } catch {
            return nil
        }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { return nil }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              // Keyed by the language of each section on the page, so "chat" carries both an
              // `en` and an `fr` entry. Taking only the requested one is what makes the picker
              // mean anything; a page with no section in that language is a miss, not English.
              let entries = root[language] as? [[String: Any]] else { return nil }
        let groups: [DefGroup] = entries.compactMap { e in
            guard let pos = e["partOfSpeech"] as? String,
                  let defs = e["definitions"] as? [[String: Any]] else { return nil }
            let texts = defs.compactMap { $0["definition"] as? String }
                .map(stripTags)
                .filter { !$0.isEmpty }
                .prefix(4)
            return texts.isEmpty ? nil : DefGroup(pos: pos, defs: Array(texts))
        }
        return groups.isEmpty ? nil : Definitions(edition: edition, groups: groups)
    }

    static func etymology(_ word: String, section: String) async throws -> [ChainLink] {
        try chain(fromWikitext: try await wikitext(word), section: section)
    }

    /// The page's raw wikitext, which carries both the etymology and the pronunciation.
    static func wikitext(_ word: String) async throws -> String {
        var comps = URLComponents(string: "\(host)/w/api.php")!
        comps.queryItems = [
            .init(name: "action", value: "parse"), .init(name: "page", value: word),
            .init(name: "prop", value: "wikitext"), .init(name: "format", value: "json"),
        ]
        let (data, _) = try await load(comps.url!)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parse = root["parse"] as? [String: Any],
              let wikitext = (parse["wikitext"] as? [String: Any])?["*"] as? String else { return "" }
        return wikitext
    }

    /// An ancestor's own entry: its language's section, or the Reconstruction page for a starred form. Same rule as the web.
    static func ancestorURL(_ ancestor: String, langCode: String) -> URL {
        let name = Catalog.ancestorLanguages[langCode] ?? Catalog.wordLanguages.first { $0.code == langCode }?.section ?? ""
        let slug = name.replacingOccurrences(of: " ", with: "_")
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "-._~"))) ?? s }
        if ancestor.hasPrefix("*"), !name.isEmpty {
            return URL(string: "\(host)/wiki/Reconstruction:\(enc(slug))/\(enc(String(ancestor.dropFirst())))")!
        }
        return URL(string: "\(host)/wiki/\(enc(ancestor))" + (name.isEmpty ? "" : "#\(enc(slug))"))!
    }

    /// What relatives share: the {{root}} the entry names, else its oldest ancestor. Same rule as the web.
    static func rootQuery(_ section: String, chain: [ChainLink], langCode: String) -> String? {
        if let open = section.range(of: "{{root|") {
            let params = section[open.upperBound...].prefix { $0 != "}" }.split(separator: "|").prefix(3)
            if params.count == 3 { return "root|" + params.joined(separator: "|") }
        }
        guard let last = chain.last else { return nil }
        return "\(langCode)|\(last.langCode)|\(last.ancestor)"
    }

    /// Up to twelve other single words whose entries cite the same root, lowercase, no repeats.
    static func relatives(of word: String, titles: [String]) -> [String] {
        var seen: Set<String> = [word]
        return Array(titles.map { $0.lowercased() }.filter { !$0.contains(" ") && seen.insert($0).inserted }.prefix(12))
    }

    static func relatives(of word: String, rootQuery: String) async -> [String] {
        var comps = URLComponents(string: "\(host)/w/api.php")!
        comps.queryItems = [
            .init(name: "action", value: "query"), .init(name: "list", value: "search"),
            .init(name: "srsearch", value: "insource:\"\(rootQuery)\""), .init(name: "srnamespace", value: "0"),
            .init(name: "srlimit", value: "30"), .init(name: "format", value: "json"),
        ]
        guard let (data, _) = try? await URLSession.shared.data(for: request(comps.url!)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hits = (root["query"] as? [String: Any])?["search"] as? [[String: Any]] else { return [] }
        return relatives(of: word, titles: hits.compactMap { $0["title"] as? String })
    }

    /// Up to six completions for a prefix: single words that extend it, lowercase, no repeats. Same rule as the web.
    static func suggest(from titles: [String], query: String) -> [String] {
        var seen = Set<String>()
        return Array(titles.map { $0.lowercased() }
            .filter { $0.hasPrefix(query) && $0 != query && !$0.contains(" ") && seen.insert($0).inserted }
            .prefix(6))
    }

    static func suggestions(_ query: String) async -> [String] {
        var comps = URLComponents(string: "\(host)/w/api.php")!
        comps.queryItems = [
            .init(name: "action", value: "opensearch"), .init(name: "search", value: query),
            .init(name: "limit", value: "20"), .init(name: "namespace", value: "0"), .init(name: "format", value: "json"),
        ]
        guard let (data, _) = try? await URLSession.shared.data(for: request(comps.url!)),
              let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
              root.count > 1, let titles = root[1] as? [String] else { return [] }
        return suggest(from: titles, query: query)
    }

    /// The first IPA transcription in the language section, like "/wɜːd/", or nil. Same rule as the web.
    static func ipa(fromWikitext wikitext: String, section name: String) -> String? {
        guard let body = languageSection(wikitext, named: name),
              let open = body.range(of: "{{IPA|"),
              let close = body[open.upperBound...].range(of: "}}") else { return nil }
        let params = body[open.upperBound..<close.lowerBound].split(separator: "|").dropFirst()   // first is the language code
        return params.first { !$0.contains("=") && !$0.isEmpty }.map(String.init)
    }

    /// Body of the `==Name==` language section, or nil. Stops at the next level-2 heading.
    static func languageSection(_ wikitext: String, named name: String) -> Substring? {
        let pattern = "(?m)^==\\s*\(NSRegularExpression.escapedPattern(for: name))\\s*==\\s*$"
        guard let heading = wikitext.range(of: pattern, options: .regularExpression) else { return nil }
        let after = wikitext[heading.upperBound...]
        guard let next = after.range(of: "(?m)^==[^=]", options: .regularExpression) else { return after }
        return after[..<next.lowerBound]
    }

    /// Pure: wikitext in, ancestry chain out. Split from `etymology` so it is testable offline.
    static func chain(fromWikitext wikitext: String, section name: String) throws -> [ChainLink] {
        // Without this scoping the first ===Etymology=== on the page wins, which for a word
        // spelled the same in several languages ("chat") is somebody else's history.
        guard let section = languageSection(wikitext, named: name) else { return [] }
        guard let secRange = section.range(of: "===?Etymology[^=]*===?\\n", options: .regularExpression) else { return [] }
        let after = section[secRange.upperBound...]
        let body = after.range(of: "\\n===?[^=]", options: .regularExpression)
            .map { String(after[..<$0.lowerBound]) } ?? String(after)
        let re = try NSRegularExpression(pattern: "\\{\\{(inh\\+?|der\\+?|bor\\+?)\\|[^|]*\\|([^|}]+)\\|([^|}]*)")
        let ns = body as NSString
        var chain: [ChainLink] = []
        for m in re.matches(in: body, range: NSRange(location: 0, length: ns.length)) {
            let relKey = ns.substring(with: m.range(at: 1)).replacingOccurrences(of: "+", with: "")
            let langKey = ns.substring(with: m.range(at: 2))
            let ancestor = ns.substring(with: m.range(at: 3))
            guard let rel = rels[relKey], !ancestor.isEmpty, ancestor != "-" else { continue }   // "-" is Wiktionary for "no word given"
            chain.append(ChainLink(rel: rel, langCode: langKey, ancestor: ancestor))
            if chain.count >= 10 { break }
        }
        return chain
    }

    /// A photo for the word itself, from Wikipedia's own summary endpoint — the one page most
    /// likely to carry a real photo of the thing the word names, rather than a stock-photo search.
    /// Best-effort: any failure (no article, no image, offline) just means no photo.
    static func photo(_ word: String) async -> URL? {
        let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? word
        guard let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/\(encoded)") else { return nil }
        guard let (data, resp) = try? await URLSession.shared.data(for: request(url)),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let source = (root["originalimage"] as? [String: Any])?["source"] as? String
                ?? (root["thumbnail"] as? [String: Any])?["source"] as? String
        else { return nil }
        return URL(string: source)
    }

    /// What the reader typed as a word to look up: trimmed and lowercase, except in German, where a capital is part of a noun.
    static func normalized(_ query: String, language: String) -> String {
        let word = query.trimmingCharacters(in: .whitespaces)
        return language == "de" ? word : word.lowercased()
    }

    /// The page titles to try, in order. Titles are case sensitive, so German tries the verb and the noun ("wasser", "Wasser").
    static func spellings(_ word: String, language: String) -> [String] {
        guard language == "de" else { return [word] }
        return [word] + [word.lowercased(), word.capitalized].filter { $0 != word }
    }

    /// Throws only on transport failure, so the UI can tell "offline" from "no such word".
    /// Only the etymology request can throw: a failed definition lookup leaves the etymology.
    static func entry(_ word: String, language: WordLanguage) async throws -> Entry? {
        async let d = definitions(word, language: language.code)
        async let w = wikitext(word)
        async let p = photo(word)
        let (found, text, photoURL) = try await (d, w, p)
        let chain = try chain(fromWikitext: text, section: language.section)
        if found == nil && chain.isEmpty { return nil }
        return Entry(word: word, definitions: found, chain: chain, photoURL: photoURL,
                     ipa: ipa(fromWikitext: text, section: language.section),
                     rootQuery: rootQuery(languageSection(text, named: language.section).map(String.init) ?? "", chain: chain, langCode: language.code))
    }
}

// MARK: - UI

/// Stable per-word hue (same formula as web's `hueForWord`), so the same word always paints
/// the same hue across platforms. Only the blues, 200 to 239: never beige or brown.
private func hueForWord(_ word: String) -> Double {
    var h: UInt32 = 0
    for scalar in word.unicodeScalars { h = h &* 31 &+ scalar.value }
    return Double(200 + h % 40)
}

/// One flat per-word tint behind the list. ponytail: no blobs, no gradients, no drift;
/// the photo card carries the mood when there is one, and a plain wash keeps the text easy to read.
private struct WordBackground: View {
    var hue: Double

    var body: some View {
        ZStack {
            Color(hue: hue / 360, saturation: 0.45, brightness: 0.55)
            // The Mac's cards are see-through where the iPhone's are solid, so it dims the tint further.
#if os(macOS)
            Color.black.opacity(0.65)
#else
            Color.black.opacity(0.5)
#endif
        }
        .ignoresSafeArea()
    }
}

/// The word's own photo as a picture card behind the headword, like LookUp's word cards. It darkens
/// towards the bottom, where the white text sits. Words with no Wikipedia photo (proper nouns aside,
/// most dictionary words, verbs and function words, never will) get no card.
private struct PhotoCard: View {
    let url: URL

    var body: some View {
        Color.white.opacity(0.1)
            .overlay {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
            }
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0),
                                       .init(color: .black.opacity(0.6), location: 0.5),
                                       .init(color: .black.opacity(0.8), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .allowsHitTesting(false)   // the cropped-off part of the photo would still take taps
            .accessibilityHidden(true)
    }
}

/// brand/mark.svg on its 1024 grid: a word on top, its two roots below, joined by a fork.
struct EponymMark: Shape {
    func path(in r: CGRect) -> Path {
        let s = min(r.width, r.height) / 1024, ox = r.midX - 512 * s, oy = r.midY - 512 * s
        let pt = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * s, y: oy + y * s) }
        var fork = Path()
        fork.move(to: pt(512, 310)); fork.addLine(to: pt(512, 462))
        fork.addCurve(to: pt(340, 712), control1: pt(512, 570), control2: pt(340, 562))
        fork.move(to: pt(512, 462))
        fork.addCurve(to: pt(684, 712), control1: pt(512, 570), control2: pt(684, 562))
        var p = fork.strokedPath(StrokeStyle(lineWidth: 76 * s, lineCap: .round, lineJoin: .round))
        for (x, y, rad) in [(512.0, 284.0, 104.0), (340, 738, 88), (684, 738, 88)] {
            p.addEllipse(in: CGRect(x: ox + (x - rad) * s, y: oy + (y - rad) * s, width: 2 * rad * s, height: 2 * rad * s))
        }
        return p
    }
}

/// Launch splash: the mark draws in and fills, holds until today's word is on screen, then scales away.
/// ponytail: capped at 3 s so a slow network never traps the reader behind it.
struct Splash: View {
    @Binding var shown: Bool
    let ready: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var trim: CGFloat = 0
    @State private var fill = 0.0
    @State private var out = false
    @State private var isReady = false   // the task reads this live; `ready` would be the launch-time copy
    private let accent = Color(red: 0.302, green: 0.639, blue: 1)   // #4da3ff, tokens.css --accent-light

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ZStack {
                EponymMark().fill(accent.opacity(fill))
                EponymMark().trim(from: 0, to: trim).stroke(accent, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
            }
            .frame(width: 140, height: 140)
            .scaleEffect(out ? 3 : 1)
        }
        .opacity(out ? 0 : 1)
        .accessibilityHidden(true)
        .onChange(of: ready, initial: true) { _, now in isReady = now }
        .task {
            if reduceMotion { trim = 1; fill = 1 } else {
                withAnimation(.easeInOut(duration: 0.5)) { trim = 1 }
                try? await Task.sleep(for: .milliseconds(450))
                withAnimation(.easeIn(duration: 0.25)) { fill = 1 }
                try? await Task.sleep(for: .milliseconds(300))
            }
            for _ in 0..<45 where !isReady { try? await Task.sleep(for: .milliseconds(50)) }
            withAnimation(.easeIn(duration: reduceMotion ? 0.2 : 0.35)) { out = true }
            try? await Task.sleep(for: .milliseconds(380))
            shown = false
        }
    }
}

#if !ACTION_EXTENSION
/// The welcome: what the app does, in three rows, for someone who has just installed it. The web shows the same one.
struct WelcomeView: View {
    @EnvironmentObject private var settings: Settings
    @Environment(\.dismiss) private var dismiss
    private let accent = Color(red: 0.039, green: 0.384, blue: 0.847)   // #0a62d8, tokens.css --accent

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 32) {
                    VStack(spacing: 12) {
                        EponymMark().fill(accent).frame(width: 80, height: 80).accessibilityHidden(true)
                        Text(settings.t("ui.tagline"))
                            .font(.root(.title, .bold))
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                    }
                    VStack(alignment: .leading, spacing: 24) {
                        row("magnifyingglass", "ui.welcome1")
                        row("arrow.triangle.branch", "ui.welcome2")
                        row("bookmark", "ui.welcome3")
                    }
                }
                .padding(.top, 48)
                .padding(.horizontal, 32)
                .padding(.bottom, 24)
            }
            Button { dismiss() } label: {
                Text(settings.t("ui.continue"))
                    .font(.root(.body, .semibold))
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .foregroundStyle(.white)
                    .background(accent, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .padding(24)
        }
#if os(macOS)
        .frame(width: 440, height: 520)
#endif
    }

    private func row(_ symbol: String, _ key: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(accent)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(settings.t(key)).font(.root(.body, .semibold))
                Text(settings.t(key + "b")).font(.root(.subheadline)).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
#endif

/// Says a word aloud with the device's own voice, in the word's language when one is installed.
@MainActor
enum Voice {
    private static let synth = AVSpeechSynthesizer()
    static func speak(_ word: String, language: String) {
        synth.stopSpeaking(at: .immediate)
        let u = AVSpeechUtterance(string: word)
        u.voice = AVSpeechSynthesisVoice(language: language)
        synth.speak(u)
    }
}

/// One generation of the root tree: a rail with a dot on the leading edge, the content beside it.
/// The rail runs the full row height, so consecutive rows draw one unbroken line.
struct TreeRow<Content: View>: View {
    let top: Bool, first: Bool, last: Bool
    @ViewBuilder let content: Content
    private static var accent: Color { Color(red: 0.039, green: 0.384, blue: 0.847) }   // #0a62d8, tokens.css --accent

    var body: some View {
        HStack(spacing: 12) {
            VStack(spacing: 0) {
                Rectangle().fill(first ? .clear : Self.accent.opacity(0.45)).frame(width: 2)
                Circle().fill(Self.accent).frame(width: top ? 14 : 10, height: top ? 14 : 10)
                Rectangle().fill(last ? .clear : Self.accent.opacity(0.45)).frame(width: 2)
            }
            .frame(width: 14)
            content.padding(.vertical, 11).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The inset grouped list: List on iPhone and iPad; on the Mac, where List draws no cards,
/// a grouped Form draws the same ones.
struct Page<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
#if os(macOS)
        Form { content }.formStyle(.grouped)
#else
        List { content }
#endif
    }
}

/// Lays capsules out in rows, wrapping at the container's width.
struct Flow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(subviews, width: proposal.width ?? .infinity).last.map { CGSize(width: proposal.width ?? $0.maxX, height: $0.maxY) } ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, rows(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    /// One frame per subview, left to right, wrapping when the next one would not fit.
    private func rows(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        return subviews.map { subview in
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            defer { x += size.width + spacing; rowHeight = max(rowHeight, size.height) }
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
    }
}

/// A saved or recent word: the word and its word language, the same shape the web app keeps.
struct ShelfWord: Codable, Hashable {
    let w: String
    let l: String
}

/// Saved and recent words in UserDefaults, newest first. ponytail: no sync; add iCloud when someone asks.
enum Shelf {
    static let savedKey = "wordroot.saved", recentKey = "wordroot.recent"
    static func load(_ key: String) -> [ShelfWord] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([ShelfWord].self, from: data)) ?? []
    }
    static func store(_ list: [ShelfWord], _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(list), forKey: key)
    }
    /// `word` first, its older copy dropped, at most `max` kept.
    static func adding(_ word: ShelfWord, to list: [ShelfWord], max: Int) -> [ShelfWord] {
        Array(([word] + list.filter { $0 != word }).prefix(max))
    }
}

struct ContentView: View {
    @EnvironmentObject private var settings: Settings
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var pro = ProStore.shared
    @State private var query = ""
    @State private var entry: Entry?
    @State private var loading = false
    @State private var failed = false
    @State private var showingSettings = false
    @State private var onSaved = false   // the Saved tab was the last one tapped
    @State private var searchTask: Task<Void, Never>?
    @State private var completions: [String] = []
    @State private var kin: [String] = []
    @State private var completionTask: Task<Void, Never>?
    @State private var saved = Shelf.load(Shelf.savedKey)
    @State private var recent = Shelf.load(Shelf.recentKey)
    // Store screenshots launch with -UITEST_WORD and skip it.
    @State private var splash = UserDefaults.standard.string(forKey: "UITEST_WORD") == nil

#if !ACTION_EXTENSION
    /// Shown once, after the opening. Screenshots and UI tests launch with -UITEST_WORD and skip it.
    @AppStorage("wordroot.welcomed") private var welcomed = false
    private var showingWelcome: Binding<Bool> {
        Binding(get: { !welcomed && !splash && UserDefaults.standard.string(forKey: "UITEST_WORD") == nil },
                set: { if !$0 { welcomed = true } })
    }
#endif

    private func isSaved(_ word: String) -> Bool { saved.contains(ShelfWord(w: word, l: settings.wordLanguage)) }

    private func toggleSaved(_ word: String) {
        let item = ShelfWord(w: word, l: settings.wordLanguage)
        guard isSaved(word) || ProLimit.canSave(count: saved.count, isPro: pro.isPro) else { pro.showingPlans = true; return }
        saved = isSaved(word) ? saved.filter { $0 != item } : Shelf.adding(item, to: saved, max: 1000)
        Shelf.store(saved, Shelf.savedKey)
    }

    private func remember(_ word: String) {
        guard !word.isEmpty else { return }
        recent = Shelf.adding(ShelfWord(w: word, l: settings.wordLanguage), to: recent, max: 8)
        Shelf.store(recent, Shelf.recentKey)
    }

    /// Saved or recent words for the current word language, as chips: a long list of rows
    /// pushed today's word off the first screen.
    @ViewBuilder private func shelfSection(_ key: String, _ list: [ShelfWord]) -> some View {
        let words = list.filter { $0.l == settings.wordLanguage }.map(\.w)
        if !words.isEmpty {
            Section {
                chips(words)
            } header: {
                Text(settings.t(key)).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
            }
        }
    }

    /// Words as capsules that wrap; tapping one looks it up. Saved, recent, affixes and same-root words share it.
    private func chips(_ words: [String], remember keep: Bool = true) -> some View {
        Flow(spacing: 8) {
            ForEach(words, id: \.self) { word in
                Button {
                    query = word
                    if keep { remember(word) }
                } label: {
                    Text(verbatim: word).font(.root(.subheadline))
                        .padding(.horizontal, 16).frame(height: 36)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }

    /// The line above an entry, with the save toggle at its end.
    /// The word itself, large, is the title; there is no app name on screen.
    /// With a photo it sits at the foot of a picture card as wide as the cards below.
    private func entryHeader(_ title: String?, _ word: String, ipa: String?, photo: URL?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let title { Text(title).font(.root(.subheadline, .semibold)).textCase(nil) }
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(verbatim: word).font(.root(.largeTitle, .bold)).textCase(nil)
                Spacer()
                Button {
                    Voice.speak(word, language: settings.wordLanguage)
                } label: {
                    Image(systemName: "speaker.wave.2").font(.title2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(settings.t("ui.speak"))
                Button {
                    toggleSaved(word)
                } label: {
                    Image(systemName: isSaved(word) ? "bookmark.fill" : "bookmark").font(.title2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(settings.t(isSaved(word) ? "ui.unsave" : "ui.save"))
            }
            if let ipa { Text(verbatim: ipa).font(.root(.body)).opacity(0.8).textCase(nil) }
        }
        .padding(photo == nil ? 0 : 20)
        .frame(maxWidth: .infinity, minHeight: photo == nil ? nil : 280, alignment: .bottomLeading)
        .background { if let photo { PhotoCard(url: photo) } }
        .padding(.bottom, 8)
        .foregroundStyle(.white)
        .listRowInsets(photo == nil ? nil : EdgeInsets())
    }

    /// The Wiktionary edition whose definitions would be in the reader's own language.
    private var readerEdition: String {
        Wiktionary.readerEdition(for: settings.uiLanguage)
    }

    private func readerWiktionaryURL(for word: String) -> URL? {
        let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? word
        return URL(string: "https://\(readerEdition).wiktionary.org/wiki/\(encoded)")
    }

    /// Today's word in the current word language, or nil if we ship no list for it —
    /// better than offering an English word that has no entry in the selected language.
    private var wordOfTheDay: String? {
        guard let list = Catalog.wordsOfTheDay[settings.wordLanguage], !list.isEmpty else { return nil }
        return list[Int(Date().timeIntervalSince1970 / 86400) % list.count]
    }

    private func randomWord() {
        let current = Wiktionary.normalized(query, language: settings.wordLanguage)
        if let word = Catalog.wordsOfTheDay[settings.wordLanguage]?.filter({ $0 != current }).randomElement() {
            query = word
        }
    }

    private var settingsPage: some View {
        LanguageSettingsView()
            .environmentObject(settings)
            .environment(\.locale, Locale(identifier: settings.uiLanguage))
            .environment(\.layoutDirection, settings.isRightToLeft ? .rightToLeft : .leftToRight)
    }

    var body: some View {
        container
            .overlay { if splash { Splash(shown: $splash, ready: entry != nil || failed || wordOfTheDay == nil) } }
            .sheet(isPresented: $pro.showingPlans) { ProPlansView() }
#if !ACTION_EXTENSION
            .background {   // its own host: two sheets on one view drop one of them
                Color.clear.sheet(isPresented: showingWelcome) {
                    WelcomeView()
                        .environmentObject(settings)
                        .environment(\.locale, Locale(identifier: settings.uiLanguage))
                        .environment(\.layoutDirection, settings.isRightToLeft ? .rightToLeft : .leftToRight)
                }
            }
#endif
            .onSubmit(of: .search) {
                remember(Wiktionary.normalized(query, language: settings.wordLanguage))
                if failed { reload() }   // the field has not changed, so nothing else would try again
            }
            // Back from turning the connection on: try again. Today's word has nothing to submit.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                if failed { reload() }
                // Left open overnight: the home screen still shows yesterday's word.
                else if query.isEmpty, let shown = entry?.word, shown != wordOfTheDay { showToday() }
            }
#if os(macOS)
            .sheet(isPresented: $showingSettings) { settingsPage }
#endif
            .onChange(of: query) { _, q in
                let typed = Wiktionary.normalized(q, language: settings.wordLanguage)
                // An emptied field is the home screen again, so today's word comes back.
                if typed.isEmpty { showToday() } else { onSaved = false; search(typed) }
                let word = typed.lowercased()   // completions are lowercase
                completionTask?.cancel()
                guard word.count >= 2 else { completions = []; return }
                completionTask = Task {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    let found = await Wiktionary.suggestions(word)
                    if !Task.isCancelled { completions = found }
                }
            }
            .searchSuggestions {
                ForEach(completions, id: \.self) { word in
                    Text(verbatim: word).searchCompletion(word)
                }
            }
            // Switching either language invalidates what is on screen: a word only exists in
            // one language, and the chain's labels are rendered in the interface language.
            .onChange(of: settings.wordLanguage) { _, _ in
                query = ""
                showToday()
            }
            // The interface language also picks the edition the definitions come from, so it
            // has to re-run the lookup rather than only re-render the labels.
            .onChange(of: settings.uiLanguage) { _, _ in reload() }
            .task {
                // Screenshots only: `-UITEST_WORD nostalgia` opens on that word instead of the word of the day.
                if let w = UserDefaults.standard.string(forKey: "UITEST_WORD") { query = w } else if query.isEmpty, let w = wordOfTheDay { search(w) }
                // Screenshots only: `-UITEST_SETTINGS YES` opens Settings on launch.
                if UserDefaults.standard.bool(forKey: "UITEST_SETTINGS") { showingSettings = true }
            }
            // Shortcuts, Siri, Spotlight, the share sheet and the Mac Services menu hand words over through the inbox.
            .onReceive(Inbox.shared.$word.compactMap { $0 }) { word in
                showingSettings = false   // or the word would open behind Settings
                query = word
                remember(word)
                Inbox.shared.word = nil
            }
            // The widget opens its word here: eponym://word/<word> (wordroot:// still works for links made before the rename).
            .onOpenURL { url in
                if ["eponym", "wordroot"].contains(url.scheme ?? ""), url.host == "word", !url.lastPathComponent.isEmpty {
                    showingSettings = false
                    query = url.lastPathComponent
                }
            }
    }

    /// The word page: cards on the word's own tint, in a reading column on wide screens.
    private var page: some View {
        ScrollViewReader { proxy in
            Page {
#if os(iOS)
                // Home leads with today's word; the Saved tab brings the lists to the top.
                // On the Mac these live in the sidebar.
                if query.isEmpty && onSaved {
                    // With nothing saved, say how to save; without it the tab looks like it did nothing.
                    if !saved.contains(where: { $0.l == settings.wordLanguage }) {
                        Section {
                            Text(settings.t("ui.welcome3b"))
                        } header: {
                            Text(settings.t("ui.saved")).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
                        }
                    }
                    shelfSection("ui.saved", saved)
                    shelfSection("ui.recent", recent)
                }
#endif
                if loading {
                    HStack { Spacer(); ProgressView(); Spacer() }
                } else if let entry {
                    // Only today's word gets a label over it; a result is just the word.
                    Section {} header: { entryHeader(query.isEmpty && entry.word == wordOfTheDay ? settings.t("ui.wotd") : nil, entry.word, ipa: entry.ipa, photo: entry.photoURL) }
                    entrySections(entry)
                } else if failed {
                    // Reachable on launch with an empty query, so it cannot be gated on `query`.
                    Text(settings.t("ui.offline"))
                } else if !query.isEmpty {
                    Text(settings.t("ui.nothingFound"))
                }
#if os(iOS)
                if query.isEmpty && !onSaved {
                    shelfSection("ui.saved", saved)
                    shelfSection("ui.recent", recent)
                }
#endif
                // The prefix and suffix index closes the home screen; each capsule opens like any word.
                if query.isEmpty, let affixes = Catalog.affixes[settings.wordLanguage], !affixes.isEmpty {
                    Section {
                        chips(affixes, remember: false)
                    } header: {
                        Text(settings.t("ui.affixes")).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
                    }
                    .id("affixes")
                }
            }
            .scrollContentBackground(.hidden)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .task(id: "\(entry?.word ?? "") \(pro.isPro)") {
                kin = []
                guard let word = entry?.word, let q = entry?.rootQuery else { return }
                guard ProLimit.isOpen(pro.isPro) else { return }
                let found = await Wiktionary.relatives(of: word, rootQuery: q)
                if entry?.word == word { kin = found }
                // Screenshots only: `-UITEST_SCROLL origin` (or `affixes`) scrolls to that section once the page is drawn.
                if let target = UserDefaults.standard.string(forKey: "UITEST_SCROLL") { proxy.scrollTo(target, anchor: .top) }
            }
            .background(WordBackground(hue: hueForWord(entry?.word ?? wordOfTheDay ?? "eponym")))
        }
    }

#if os(iOS)
    /// The system tab bar, labelled like the web's: Search, Saved, Random, Settings (Joshua 2026-11-03:
    /// the glass toolbar capsule was too small). Saved and Random are actions on the Search page, so
    /// selecting them runs the action and the selection falls back to Search.
    /// ponytail: tabs 1 and 2 carry no content of their own; give Saved its own page if it outgrows the chips.
    private var tab: Binding<Int> {
        Binding(get: { showingSettings ? 3 : 0 }, set: {
            showingSettings = $0 == 3
            onSaved = $0 == 1
            if $0 == 1 { query = "" } else if $0 == 2 { randomWord() }
        })
    }

    private var container: some View {
        TabView(selection: tab) {
            searchStack
                .tabItem { Label(settings.t("ui.tabSearch"), systemImage: "magnifyingglass") }.tag(0)
            Color.clear
                .tabItem { Label(settings.t("ui.saved"), systemImage: "bookmark") }.tag(1)
            Color.clear
                .tabItem { Label(settings.t("ui.random"), systemImage: "die.face.5") }.tag(2)
            NavigationStack { settingsPage }
                .tabItem { Label(settings.t("ui.settings"), systemImage: "gearshape") }.tag(3)
        }
    }

    private var searchStack: some View {
        NavigationStack {
            page
                // Everything drawn straight on the darkened background is white; the cards keep
                // the system look, so their text stays as it is.
                .toolbarColorScheme(.dark, for: .navigationBar)
                .toolbarBackground(.hidden, for: .navigationBar)
                // Pinned at the top like the web app; on iOS 26 the default placement folds it away.
                .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text(settings.t("ui.searchPlaceholder")))
                .navigationBarTitleDisplayMode(.inline)
                .navigationTitle("")   // no app name on screen: people know which app they opened
        }
    }
#else
    /// The Mac's own shape: search, today's word, saved and recent words in a sidebar with the
    /// controls along its bottom edge (never a top corner, Joshua 2026-10-28); the word fills the rest.
    private var container: some View {
        NavigationSplitView {
            List(selection: Binding(get: { query.isEmpty ? nil : query }, set: { if let word = $0 { query = word } })) {
                if let word = wordOfTheDay {
                    Section(settings.t("ui.wotd")) { Text(verbatim: word).tag(word) }
                }
                sidebarSection("ui.saved", saved)
                sidebarSection("ui.recent", recent)
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button(action: randomWord) { Label(settings.t("ui.random"), systemImage: "die.face.5") }
                    Spacer()
                    Button { showingSettings = true } label: { Label(settings.t("ui.settings"), systemImage: "gearshape") }
                        .labelStyle(.iconOnly)
                        .help(settings.t("ui.settings"))
                }
                .buttonStyle(.borderless)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 320)
        } detail: {
            page.toolbarBackground(.hidden, for: .windowToolbar)
        }
        .searchable(text: $query, placement: .sidebar, prompt: Text(settings.t("ui.searchPlaceholder")))
        .navigationTitle("")   // no app name on screen: people know which app they opened
        // The page sits on a dimmed tint; light mode's dark text and see-through cards vanish on it.
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private func sidebarSection(_ key: String, _ list: [ShelfWord]) -> some View {
        let words = list.filter { $0.l == settings.wordLanguage }
        if !words.isEmpty {
            Section(settings.t(key)) {
                ForEach(words, id: \.self) { Text(verbatim: $0.w).tag($0.w) }
            }
        }
    }
#endif

    @ViewBuilder
    private func entrySections(_ entry: Entry) -> some View {
        if let definitions = entry.definitions {
            ForEach(definitions.groups) { group in
                Section {
                    ForEach(group.items) { def in
                        // A hanging indent: wrapped lines line up with the text, not the number.
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(verbatim: "\(def.n).").monospacedDigit().foregroundStyle(.secondary)
                                .frame(minWidth: 18, alignment: .leading)
                            Text(verbatim: def.text)
                        }
                    }
                } header: {
                    Text(group.pos).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
                }
            }
            // Say so when the reader asked for one language and got English prose, rather than
            // letting them wonder — and offer the one route to definitions in their own language.
            if definitions.edition != readerEdition, let url = readerWiktionaryURL(for: entry.word) {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(settings.t("ui.definitionsInEnglish"))
                        Link(settings.t("ui.openOnWiktionary", ["wiktionary": settings.t("ui.wiktionary")]),
                             destination: url)
                    }
                    .font(.root(.caption))
                    .foregroundStyle(.secondary)
                }
            }
        }
        if !entry.chain.isEmpty {
            // The root tree: the word on top, each ancestor a dot further down one line, like the mark.
            // One row, so no separator or row padding breaks the rail between generations.
            Section {
              VStack(spacing: 0) {
                TreeRow(top: true, first: true, last: false) {
                    Text(verbatim: entry.word).font(.root(.body, .bold))
                }
                ForEach(Array(entry.chain.enumerated()), id: \.element.id) { index, link in
                    TreeRow(top: false, first: false, last: index == entry.chain.count - 1) {
                        Link(destination: Wiktionary.ancestorURL(link.ancestor, langCode: link.langCode)) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: link.ancestor).font(.root(.body, .semibold)).foregroundStyle(.primary)
                                // Ancestor first, relation and language beneath: a single run-on line
                                // cannot be reordered per language, and word order differs across the
                                // twelve locales.
                                Text(verbatim: "\(settings.t(link.rel)) · \(settings.languageName(link.langCode))")
                                    .font(.root(.caption))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)   // a Link tints its whole label; the tree keeps the list's own colours
                    }
                }
              }
              .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
            } header: {
                Text(settings.t("ui.origin")).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
            }
            .id("origin")
        }
        if !kin.isEmpty {
            Section {
                chips(kin)
            } header: {
                Text(settings.t("ui.sameRoot")).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
            }
        }
        if !ProLimit.isOpen(pro.isPro), entry.rootQuery != nil {
            Section {
                Text(settings.t("ui.sameRootPro"))
                ProRow()
            } header: {
                Text(settings.t("ui.sameRoot")).font(.root(.subheadline, .semibold)).foregroundStyle(.white)
            }
            .id("family")
        }
        // CC BY-SA 4.0 requires attribution; App Review flags uncredited third-party content.
        Section {
            Text(settings.t("ui.attribution"))
                .font(.root(.caption))
                .foregroundStyle(.secondary)
        }
    }

    /// Back to the home screen. The last result goes first, or it would sit under the "Word of the day" label.
    private func showToday() {
        searchTask?.cancel()
        entry = nil
        failed = false
        loading = false   // a cancelled search never gets to clear it
        if let w = wordOfTheDay { search(w) }
    }

    /// Looks up what is on screen again: the typed word, or today's on the home screen.
    private func reload() {
        let typed = Wiktionary.normalized(query, language: settings.wordLanguage)
        search(typed.isEmpty ? (wordOfTheDay ?? "") : typed)
    }

    private func search(_ word: String) {
        searchTask?.cancel()
        // A cancelled lookup never clears its own spinner, so an empty search clears it here.
        guard !word.isEmpty else { entry = nil; failed = false; loading = false; return }
        let language = settings.word
        if entry == nil { loading = true }   // or "nothing found" shows before the lookup has even started
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            loading = true
            // Not `try?`: it flattens Entry?? to Entry?, which would merge a transport
            // failure back into the "no such word" case this whole branch exists to separate.
            do {
                var result: Entry?
                for spelling in Wiktionary.spellings(word, language: language.code) where result == nil {
                    result = try await Wiktionary.entry(spelling, language: language)
                }
                guard !Task.isCancelled else { return }
                entry = result
                failed = false
            } catch {
                guard !Task.isCancelled else { return }
                entry = nil
                failed = true
            }
            loading = false
        }
    }
}

struct LanguageSettingsView: View {
    @EnvironmentObject private var settings: Settings
    @Environment(\.dismiss) private var dismiss

    /// Word languages sorted by their name in the reader's own language.
    private var wordLanguages: [WordLanguage] {
        Catalog.wordLanguages.sorted {
            settings.languageName($0.code)
                .localizedCaseInsensitiveCompare(settings.languageName($1.code)) == .orderedAscending
        }
    }

    var body: some View {
#if os(iOS)
        // Its own tab, not a modal (Joshua 2026-10-30).
        form
#else
        NavigationStack {
            form
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(settings.t("ui.done")) { dismiss() }
                    }
                }
        }
        .frame(width: 460, height: 480)
#endif
    }

    private var form: some View {
            Form {
                Section(settings.t("ui.language")) {
                    Picker(settings.t("ui.wordLanguage"), selection: $settings.wordLanguage) {
                        ForEach(wordLanguages) { language in
                            Text(settings.languageName(language.code)).tag(language.code)
                        }
                    }
                    Picker(settings.t("ui.interfaceLanguage"), selection: $settings.uiLanguage) {
                        ForEach(Catalog.uiLanguages) { language in
                            // The endonym, so a reader can find their language without already
                            // being able to read the current one.
                            Text(language.endonym).tag(language.code)
                        }
                    }
                }
#if !ACTION_EXTENSION
                if ProStore.canSell {
                    Section { ProRow() } header: { Text(verbatim: "Eponym Pro") } footer: { ProFooter().font(.root(.caption)) }
                }
#endif
                // The brand lives here, not on the main screen (Joshua 2026-10-28).
                Section {
                    HStack(spacing: 12) {
                        Image("AboutIcon").resizable().frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 12.3, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "Eponym").font(.root(.headline, .semibold))
                            Text(settings.t("ui.tagline")).font(.root(.subheadline)).foregroundStyle(.secondary)
                            Text(verbatim: "\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "") (\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""))")
                                .font(.root(.caption)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    Link(settings.t("ui.about"), destination: URL(string: "https://eponym.jaybulb.com/about/")!)
                    Link(settings.t("ui.privacy"), destination: URL(string: "https://eponym.jaybulb.com/privacy.html")!)
                    Link(destination: URL(string: "https://github.com/nulljosh/eponym")!) { Text(verbatim: "GitHub") }
                } header: {
                    Text(settings.t("ui.about"))
                } footer: {
                    Text(settings.t("ui.attribution")).font(.root(.caption))
                }
            }
            .formStyle(.grouped)
            .navigationTitle(settings.t("ui.settings"))
    }
}
