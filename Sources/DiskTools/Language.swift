import Foundation

/// Fordítandó szöveg: a kulcs maga a magyar mondat, benne a behelyettesített értékek helyén „%@” áll.
struct LocalizedText: ExpressibleByStringInterpolation {
    struct StringInterpolation: StringInterpolationProtocol {
        var key = ""
        var values: [String] = []
        init(literalCapacity: Int, interpolationCount: Int) { key.reserveCapacity(literalCapacity + 2 * interpolationCount) }
        mutating func appendLiteral(_ literal: String) { key += literal }
        mutating func appendInterpolation<T>(_ value: T) {
            key += "%@"
            values.append("\(value)")
        }
    }

    let key: String
    let values: [String]

    init(stringLiteral value: String) { key = value; values = [] }
    init(stringInterpolation s: StringInterpolation) { key = s.key; values = s.values }
}

/// A szöveg az app nyelvén. A fordítások a Resources/<nyelv>.lproj/Localizable.strings fájlokban vannak;
/// ami hiányzik, magyarul jelenik meg. (A hiányokat a scripts/l10n.py ellenőrzi.)
func L(_ text: LocalizedText) -> String {
    Language.fill(Language.current.table[text.key] ?? text.key, text.values)
}

/// Az app nyelve. Alapból a rendszeré; a saját választás a macOS szokásos, alkalmazásonkénti nyelvbeállításába kerül
/// (ugyanoda, ahová a Rendszerbeállítások › Nyelv és régió is írja). Az app szövegei azonnal váltanak, a rendszertől
/// kapott menük és párbeszédablakok a következő indításkor.
enum Language {
    /// Új nyelvhez egy új .lproj mappa és egy sor itt kell (meg az Info.plist nyelvlistája).
    static let all: [(code: String, name: String)] = [
        ("hu", "Magyar"), ("en", "English"), ("de", "Deutsch"), ("fr", "Français"), ("es", "Español"),
    ]

    struct State {
        let code: String
        let table: [String: String]
    }

    private static let lock = NSLock()
    private static var state = load(resolve(chosen))

    /// A pillanatnyi nyelv (a háttérszálon futó műveletek is használják).
    static var current: State {
        lock.lock(); defer { lock.unlock() }
        return state
    }

    /// A felhasználó saját választása; üres, ha az app a rendszer nyelvét követi.
    static var chosen: String {
        guard let id = Bundle.main.bundleIdentifier,
              let own = UserDefaults.standard.persistentDomain(forName: id)?["AppleLanguages"] as? [String] else { return "" }
        return match(own)
    }

    /// Nyelvváltás; az üres kód a rendszer nyelvét jelenti.
    static func choose(_ code: String) {
        guard code != chosen else { return }
        if code.isEmpty {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        }
        use(resolve(code))
    }

    /// Átállás egy nyelvre a beállítás módosítása nélkül (parancssor, önteszt, előnézet).
    static func use(_ code: String) {
        let new = load(code)
        lock.lock(); state = new; lock.unlock()
    }

    static func resolve(_ code: String) -> String {
        code.isEmpty ? match(systemLanguages) : code
    }

    /// A rendszer nyelvei fontossági sorrendben, az app saját beállítása nélkül.
    static var systemLanguages: [String] {
        UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String] ?? Locale.preferredLanguages
    }

    /// A kért nyelvek közül az első, amit tudunk; ha egyiket sem, akkor angol.
    static func match(_ wanted: [String]) -> String {
        for w in wanted {
            let base = w.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map { $0.lowercased() } ?? ""
            if all.contains(where: { $0.code == base }) { return base }
        }
        return "en"
    }

    static func table(_ code: String) -> [String: String] {
        guard code != "hu",
              let path = Bundle.main.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: code),
              let table = NSDictionary(contentsOfFile: path) as? [String: String] else { return [:] }
        return table
    }

    private static func load(_ code: String) -> State {
        let table = table(code)
        // Fordítás nélkül (pl. a nyers fejlesztői bináris) a számformátum is maradjon magyar.
        return State(code: table.isEmpty ? "hu" : code, table: table)
    }

    /// Az értékek beillesztése a „%@” helyekre; a fordítás „%2$@” alakkal a sorrendet is megváltoztathatja.
    static func fill(_ template: String, _ values: [String]) -> String {
        if values.isEmpty { return template }
        var out = ""
        var next = 0
        var rest = Substring(template)
        while let percent = rest.firstIndex(of: "%") {
            out += rest[..<percent]
            let tail = rest[rest.index(after: percent)...]
            if tail.first == "@" {
                if next < values.count { out += values[next] }
                next += 1
                rest = tail.dropFirst()
            } else if let n = tail.first?.wholeNumberValue, tail.dropFirst().hasPrefix("$@") {
                if (1...values.count).contains(n) { out += values[n - 1] }
                rest = tail.dropFirst(3)
            } else {
                out += "%"
                rest = tail
            }
        }
        return out + rest
    }
}
