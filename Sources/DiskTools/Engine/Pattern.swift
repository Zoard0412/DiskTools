import Foundation

/// Tesztminta: minden 512 bájtos szektor egyedi, a saját címéből és a munkamenet magjából számolható.
///   0–7. bájt:  a szektor abszolút címe (bájtban)
///   8–15. bájt: a munkamenet magja
///   16–511.:    a (cím, mag) párból származtatott álvéletlen sorozat (tömöríthetetlen)
/// Így visszaolvasáskor nemcsak az derül ki, hogy sérült-e az adat, hanem az is, ha egy MÁSIK cím adata
/// jött vissza (a hamis kapacitású eszközök jellemző tünete).
enum Pattern {
    static let sectorSize = 512

    @inline(__always)
    private static func mix(_ x: UInt64) -> UInt64 {
        var z = x
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    static func fill(_ buffer: UnsafeMutableRawPointer, count: Int, offset: UInt64, seed: UInt64) {
        precondition(count % sectorSize == 0, "A minta csak egész szektorokra írható")
        let words = buffer.assumingMemoryBound(to: UInt64.self)
        let sectors = count / sectorSize
        var w = 0
        for s in 0..<sectors {
            let base = offset &+ UInt64(s) &* 512
            words[w] = base
            words[w + 1] = seed
            var state = mix(base ^ seed)
            for k in 2..<64 {
                state = state &+ 0x9E37_79B9_7F4A_7C15
                words[w + k] = mix(state)
            }
            w += 64
        }
    }

    struct Verdict {
        var okSectors = 0
        var aliasSectors = 0     // érvényes minta, de más címről
        var emptySectors = 0     // csupa 0x00 vagy 0xFF
        var corruptSectors = 0   // egyéb eltérés
        var firstBadOffset: UInt64?
        var aliasSource: UInt64? // az első „idegen” szektorban talált eredeti cím

        var badSectors: Int { aliasSectors + emptySectors + corruptSectors }
        var allOK: Bool { badSectors == 0 }

        mutating func merge(_ o: Verdict) {
            okSectors += o.okSectors
            aliasSectors += o.aliasSectors
            emptySectors += o.emptySectors
            corruptSectors += o.corruptSectors
            if firstBadOffset == nil { firstBadOffset = o.firstBadOffset }
            if aliasSource == nil { aliasSource = o.aliasSource }
        }
    }

    /// A `buffer` tartalmát összeveti az elvárt mintával. A `scratch` legalább `count` méretű munkapuffer.
    static func verify(_ buffer: UnsafeRawPointer, count: Int, offset: UInt64, seed: UInt64,
                       scratch: UnsafeMutableRawPointer) -> Verdict {
        var v = Verdict()
        let sectors = count / sectorSize
        fill(scratch, count: count, offset: offset, seed: seed)
        if memcmp(buffer, scratch, count) == 0 {
            v.okSectors = sectors
            return v
        }
        var sectorScratch = [UInt64](repeating: 0, count: 64)
        for s in 0..<sectors {
            let p = buffer + s * sectorSize
            if memcmp(p, scratch + s * sectorSize, sectorSize) == 0 {
                v.okSectors += 1
                continue
            }
            let base = offset + UInt64(s) * 512
            if v.firstBadOffset == nil { v.firstBadOffset = base }
            let words = p.assumingMemoryBound(to: UInt64.self)
            let w0 = words[0], w1 = words[1]
            if w1 == seed, w0 != base, w0 % 512 == 0 {
                let same: Bool = sectorScratch.withUnsafeMutableBytes { sb in
                    fill(sb.baseAddress!, count: sectorSize, offset: w0, seed: seed)
                    return memcmp(p, sb.baseAddress!, sectorSize) == 0
                }
                if same {
                    v.aliasSectors += 1
                    if v.aliasSource == nil { v.aliasSource = w0 }
                    continue
                }
            }
            if isUniform(p, sectorSize) {
                v.emptySectors += 1
            } else {
                v.corruptSectors += 1
            }
        }
        return v
    }

    // Gyors SSD-n a minta számolása egy magon már mérhetően lassítaná a tesztet, ezért 1 MB-os sávokban
    // párhuzamosan készül. (Az eredmény bájtra ugyanaz, mint az egyszálú változaté.)
    private static let lane = 1 << 20

    static func fillParallel(_ buffer: UnsafeMutableRawPointer, count: Int, offset: UInt64, seed: UInt64) {
        guard count >= 2 * lane else { return fill(buffer, count: count, offset: offset, seed: seed) }
        DispatchQueue.concurrentPerform(iterations: (count + lane - 1) / lane) { i in
            let at = i * lane
            fill(buffer + at, count: min(lane, count - at), offset: offset + UInt64(at), seed: seed)
        }
    }

    static func verifyParallel(_ buffer: UnsafeRawPointer, count: Int, offset: UInt64, seed: UInt64,
                               scratch: UnsafeMutableRawPointer) -> Verdict {
        guard count >= 2 * lane else { return verify(buffer, count: count, offset: offset, seed: seed, scratch: scratch) }
        let lanes = (count + lane - 1) / lane
        var parts = [Verdict](repeating: Verdict(), count: lanes)
        parts.withUnsafeMutableBufferPointer { out in
            let slots = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: lanes) { i in
                let at = i * lane
                slots[i] = verify(buffer + at, count: min(lane, count - at), offset: offset + UInt64(at), seed: seed, scratch: scratch + at)
            }
        }
        var total = Verdict()
        parts.forEach { total.merge($0) }
        return total
    }

    /// Igaz, ha a terület csupa 0x00 vagy csupa 0xFF.
    private static func isUniform(_ p: UnsafeRawPointer, _ count: Int) -> Bool {
        let words = p.assumingMemoryBound(to: UInt64.self)
        let first = words[0]
        guard first == 0 || first == UInt64.max else { return false }
        for i in 1..<(count / 8) where words[i] != first { return false }
        return true
    }
}
