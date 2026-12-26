import Foundation

/// Megjelenítési formátumok az app nyelvén (tízes alapú mértékegységek, mint a Lemezkezelőben).
enum Fmt {
    /// Ponttal írt szám az app nyelvének tizedesjelével (angolul pont, a többi nyelven vessző).
    static func decimal(_ s: String) -> String {
        Language.current.code == "en" ? s : s.replacingOccurrences(of: ".", with: ",")
    }

    /// Mértékegység az app nyelvén: a francia az „octet” rövidítését használja (Go, Mo/s).
    static func unit(_ u: String) -> String {
        Language.current.code == "fr" ? u.replacingOccurrences(of: "B", with: "o") : u
    }

    static func num(_ v: Double, _ digits: Int) -> String {
        decimal(String(format: "%.\(digits)f", v))
    }

    /// Tízes alapú méret: 15,93 GB
    static func bytes(_ n: UInt64) -> String {
        let v = Double(n)
        if v >= 1e12 { return num(v / 1e12, 2) + " " + unit("TB") }
        if v >= 1e9 { return num(v / 1e9, 2) + " " + unit("GB") }
        if v >= 1e6 { return num(v / 1e6, 1) + " " + unit("MB") }
        if v >= 1e3 { return num(v / 1e3, 0) + " " + unit("kB") }
        return L("\(n) bájt")
    }

    /// Pontos bájtszám ezres tagolással: 15 931 539 456 bájt
    static func exactBytes(_ n: UInt64) -> String {
        var s = String(n)
        var out = ""
        while s.count > 3 {
            out = " " + s.suffix(3) + out
            s.removeLast(3)
        }
        return s + out + L(" bájt")
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "–" }
        let mb = bytesPerSecond / 1e6
        if mb >= 100 { return num(mb, 0) + " " + unit("MB/s") }
        if mb >= 10 { return num(mb, 1) + " " + unit("MB/s") }
        if mb >= 1 { return num(mb, 2) + " " + unit("MB/s") }
        return num(bytesPerSecond / 1e3, 0) + " " + unit("kB/s")
    }

    static func iops(_ v: Double) -> String {
        guard v.isFinite, v > 0 else { return "–" }
        return (v >= 100 ? num(v, 0) : num(v, 1)) + " IOPS"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "–" }
        let s = Int(seconds.rounded())
        if s < 60 { return L("\(s) mp") }
        if s < 3600 { return L("\(s / 60) p \(s % 60) mp") }
        return L("\(s / 3600) ó \((s % 3600) / 60) p")
    }

    static func percent(_ fraction: Double) -> String {
        num(fraction * 100, fraction < 0.1 ? 1 : 0) + "%"
    }

    private static let timestampFormatters: [String: DateFormatter] = Dictionary(uniqueKeysWithValues: Language.all.map { language in
        let f = DateFormatter()
        f.locale = Locale(identifier: language.code)
        if language.code == "hu" {
            f.dateFormat = "yyyy. MM. dd. HH:mm"
        } else {
            f.dateStyle = .medium
            f.timeStyle = .short
        }
        return (language.code, f)
    })

    static func timestamp(_ date: Date = Date()) -> String {
        timestampFormatters[Language.current.code]?.string(from: date) ?? ""
    }
}

/// Monoton óra másodpercben.
@inline(__always) func monotonicNow() -> Double {
    Double(DispatchTime.now().uptimeNanoseconds) / 1e9
}

let MiB: UInt64 = 1 << 20
let GiB: UInt64 = 1 << 30
