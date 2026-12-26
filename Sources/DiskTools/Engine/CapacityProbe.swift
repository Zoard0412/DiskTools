import Foundation

struct ProbeResult {
    enum Verdict {
        case genuine       // a minták alapján a teljes kapacitás valós
        case fakeLimbo     // a valós méret feletti írás elvész
        case fakeWrap      // a címek körbefordulnak (ugyanaz a terület több címen látszik)
        case damaged       // szórványos hibák: nem (csak) hamis kapacitás, hanem hibás blokkok
    }

    var announced: UInt64
    var estimatedReal: UInt64
    var precision: UInt64           // a becslés pontossága (± bájt)
    var verdict: Verdict
    var samples: [ProbeSample]
    var wrapModulus: UInt64?
    var bytesWritten: UInt64
    var restored: Bool
    var restoreFailures: Int
    var readSpeed: Double
    var writeSpeed: Double
    var duration: TimeInterval
    var notes: [String]

    var badSamples: Int { samples.filter { $0.isBad }.count }
    var isFake: Bool { verdict == .fakeLimbo || verdict == .fakeWrap }
}

/// Gyors kapacitás-ellenőrzés: a lemez teljes címtartományában elszórt mintablokkokat ír és olvas vissza.
///
/// Működés:
///  1. elmenti a mintahelyek eredeti tartalmát (a teszt végén visszaírja – az adatok megmaradnak);
///  2. egyedi, címmel jelölt mintát ír a legmagasabb címtől lefelé haladva;
///  3. az összeset visszaolvassa. A hamis eszköz elárulja magát: a valós méret felett az adat elvész,
///     vagy egy másik cím adata jön vissza (körbeforduló címzés);
///  4. hiba esetén felezéssel megkeresi a valós kapacitás határát.
///
/// A kettő hatványa szerinti rácson lévő minták garantáltan „összeütköznek”, ha az eszköz a felső
/// címbiteket eldobja, a lefelé haladó írási sorrend miatt pedig az alsó (valódi) blokk marad érvényes.
/// A teljes kiírt mennyiség (100+ MB) nagyobb, mint a hamis vezérlők írási gyorsítótára, így az nem
/// tudja elfedni az adatvesztést.
enum CapacityProbe {
    struct Plan {
        let sampleSize: Int
        let gridSpacing: UInt64
        let offsets: [UInt64]   // növekvő sorrendben
    }

    static func plan(size: UInt64, blockSize: Int, randomSeed: UInt64 = 0) -> Plan? {
        guard size >= 16 * MiB else { return nil }
        var b = Int(MiB)
        while UInt64(b) * 128 > size { b /= 2 }
        b = max(b, max(blockSize, 4096))
        var spacing: UInt64 = 1
        while spacing * 2 <= size / 64 { spacing *= 2 }
        spacing = max(spacing, UInt64(b) * 2)

        var offsets: [UInt64] = []
        var o = spacing / 2
        while o + UInt64(b) <= size {
            offsets.append(o)
            o += spacing
        }
        func free(_ x: UInt64) -> Bool {
            !offsets.contains { ($0 > x ? $0 - x : x - $0) < UInt64(b) }
        }
        // A legutolsó blokk: a hamis eszközök itt biztosan elbuknak.
        let bs = UInt64(blockSize)
        let last = (size - UInt64(b)) / bs * bs
        if free(last) { offsets.append(last) }
        // Néhány véletlen hely a rácson kívül (nem kettőhatvány szerinti hibákhoz).
        var rng = SplitMix(seed: randomSeed == 0 ? UInt64.random(in: 1...UInt64.max) : randomSeed)
        let slots = size / UInt64(b)
        var tries = 0
        var extras = 0
        while extras < 16, tries < 200, slots > 2 {
            tries += 1
            let x = (rng.next() % (slots - 1)) * UInt64(b)
            if free(x) {
                offsets.append(x)
                extras += 1
            }
        }
        return Plan(sampleSize: b, gridSpacing: spacing, offsets: offsets.sorted())
    }

    static func run(device: BlockDevice, control: JobControl, randomSeed: UInt64 = 0, sink: @escaping JobSink) throws -> ProbeResult {
        let started = monotonicNow()
        let size = device.size
        guard let plan = plan(size: size, blockSize: device.blockSize, randomSeed: randomSeed) else {
            throw JobError(L("Az eszköz túl kicsi a gyors ellenőrzéshez (legalább 16 MB kell)."))
        }
        let b = plan.sampleSize
        let offsets = plan.offsets
        let seed = UInt64.random(in: 1...UInt64.max)
        let buf = AlignedBuffer(size: b)
        let scratch = AlignedBuffer(size: b)

        var originals: [UInt64: Data] = [:]
        var written: [UInt64] = []
        var states: [UInt64: ProbeSample.State] = [:]
        var notes: [String] = []
        var bytesWritten: UInt64 = 0

        func publish() {
            sink(.probeSamples(offsets.map { ProbeSample(offset: $0, state: states[$0] ?? .pending) }))
        }

        /// Mindent visszaír, amit felülírtunk (felülről lefelé, hogy körbeforduló címzésnél is az alsó,
        /// valódi blokk kerüljön utoljára a helyére). Visszatér a sikertelen visszaállítások számával.
        /// Rendes befejezéskor csak a hibátlannak talált helyeket ellenőrzi (a hamis terület úgysem őriz meg semmit);
        /// félbeszakadt próbánál (`aborted`) még nem ismert, melyik hely jó, ezért mindet.
        func restoreAll(aborted: Bool) -> Int {
            let reportProgress = !aborted
            let targets = Array(Set(written)).sorted(by: >)
            guard !targets.isEmpty else { return 0 }
            let meter = reportProgress ? Meter(total: UInt64(targets.count * b), phase: L("Eredeti adatok visszaállítása"), base: 0.78, span: 0.17, sink: sink) : nil
            var failures = 0
            for o in targets {
                guard let d = originals[o] else { continue }
                // Az írási hiba a lenti visszaolvasásnál úgyis kiderül.
                try? d.withUnsafeBytes { try device.write(at: o, from: $0.baseAddress!, count: b) }
                meter?.add(b)
            }
            device.flush()
            // Ellenőrzés: a hibátlannak talált helyeken tényleg az eredeti adat van-e.
            let check = targets.filter { aborted || states[$0] == .ok }.sorted()
            let meter2 = reportProgress ? Meter(total: UInt64(max(check.count, 1) * b), phase: L("Visszaállítás ellenőrzése"), base: 0.95, span: 0.05, sink: sink) : nil
            for o in check {
                guard let d = originals[o] else { continue }
                do {
                    try device.read(at: o, into: buf.ptr, count: b)
                    let same = d.withUnsafeBytes { memcmp($0.baseAddress!, buf.ptr, b) == 0 }
                    if !same { failures += 1 }
                } catch {
                    failures += 1
                }
                meter2?.add(b)
            }
            return failures
        }

        /// A vezérlő esetleges írási pufferének kiürítése: a megadott mintahelyek saját mintájának
        /// újraírása körbe-körbe, amíg legalább 16 MB át nem megy rajta. (A tartalom nem változik.)
        func flushControllerCache(using targets: [UInt64]) {
            guard !targets.isEmpty else { return }
            var remaining = 16 * Int(MiB)
            var i = 0
            while remaining > 0 {
                let g = targets[i % targets.count]
                i += 1
                Pattern.fill(buf.ptr, count: b, offset: g, seed: seed)
                if (try? device.write(at: g, from: buf.ptr, count: b)) == nil { break }
                bytesWritten += UInt64(b)
                remaining -= b
            }
            device.flush()
        }

        // 1. Eredeti adatok mentése
        sink(.log(L("Gyors ellenőrzés: \(offsets.count) mintahely, egyenként \(Fmt.bytes(UInt64(b))).")))
        publish()
        var meter = Meter(total: UInt64(offsets.count * b), phase: L("Eredeti adatok mentése"), base: 0, span: 0.18, sink: sink)
        var readBytes = 0
        let readStart = monotonicNow()
        for o in offsets {
            try control.check()
            do {
                try device.read(at: o, into: buf.ptr, count: b)
                originals[o] = Data(bytes: buf.ptr, count: b)
                readBytes += b
            } catch let e as DiskIOError {
                if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben.")) }
                states[o] = .ioError
            }
            meter.add(b)
        }
        let readSpeed = Double(readBytes) / max(monotonicNow() - readStart, 0.001)
        publish()

        var writeSpeed = 0.0
        var analysis: (verdict: ProbeResult.Verdict, real: UInt64, precision: UInt64, wrap: UInt64?)
        do {
            // 2. Minta írása felülről lefelé
            meter = Meter(total: UInt64(offsets.count * b), phase: L("Tesztminta írása"), base: 0.18, span: 0.30, sink: sink)
            let writeStart = monotonicNow()
            var wroteBytes = 0
            for o in offsets.reversed() {
                try control.check()
                if states[o] == .ioError { meter.add(b); continue }
                Pattern.fill(buf.ptr, count: b, offset: o, seed: seed)
                do {
                    written.append(o)
                    try device.write(at: o, from: buf.ptr, count: b)
                    wroteBytes += b
                    bytesWritten += UInt64(b)
                } catch let e as DiskIOError {
                    if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben.")) }
                    states[o] = .ioError
                }
                meter.add(b)
            }
            device.flush()
            writeSpeed = Double(wroteBytes) / max(monotonicNow() - writeStart, 0.001)
            // A legalsó (legvalószínűbben valódi) mintahelyek újraírásával kiszorítjuk a pufferből
            // a magas címekre írt adatot, hogy a visszaolvasás biztosan a tárolóból jöjjön.
            flushControllerCache(using: Array(offsets.filter { states[$0] != .ioError }.prefix(4)))

            // 3. Visszaolvasás alulról felfelé
            meter = Meter(total: UInt64(offsets.count * b), phase: L("Visszaolvasás és ellenőrzés"), base: 0.48, span: 0.20, sink: sink)
            var lastPublish = monotonicNow()
            for o in offsets {
                try control.check()
                if states[o] == .ioError { meter.add(b); continue }
                do {
                    try device.read(at: o, into: buf.ptr, count: b)
                    let v = Pattern.verify(buf.ptr, count: b, offset: o, seed: seed, scratch: scratch.ptr)
                    if v.allOK {
                        states[o] = .ok
                    } else if v.aliasSectors > 0, let src = v.aliasSource {
                        states[o] = .alias(src - src % UInt64(b))
                    } else if v.emptySectors >= v.corruptSectors {
                        states[o] = .empty
                    } else {
                        states[o] = .corrupt
                    }
                } catch let e as DiskIOError {
                    if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben.")) }
                    states[o] = .ioError
                }
                meter.add(b)
                if monotonicNow() - lastPublish > 0.25 {
                    lastPublish = monotonicNow()
                    publish()
                }
            }
            publish()

            // 4. Kiértékelés, szükség esetén a határ finomítása felezéssel
            func isBad(_ o: UInt64) -> Bool {
                switch states[o] {
                case .some(.ok): return false
                default: return true
                }
            }

            /// Egyetlen blokk önálló tárolóképességének próbája (a határkereséshez).
            func blockHolds(_ o: UInt64, busters: [UInt64]) throws -> Bool {
                try control.check()
                do {
                    if originals[o] == nil {
                        try device.read(at: o, into: buf.ptr, count: b)
                        originals[o] = Data(bytes: buf.ptr, count: b)
                    }
                    Pattern.fill(buf.ptr, count: b, offset: o, seed: seed)
                    written.append(o)
                    try device.write(at: o, from: buf.ptr, count: b)
                    bytesWritten += UInt64(b)
                    flushControllerCache(using: busters)
                    try device.read(at: o, into: buf.ptr, count: b)
                    return Pattern.verify(buf.ptr, count: b, offset: o, seed: seed, scratch: scratch.ptr).allOK
                } catch let e as DiskIOError {
                    if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben.")) }
                    return false
                }
            }

            func bisect(lowGood: UInt64, highBad: UInt64) throws -> (real: UInt64, precision: UInt64) {
                var lo = lowGood      // eddig biztosan jó
                var hi = highBad      // itt már biztosan rossz
                // A puffer kiürítéséhez használt helyek: jó minták a határ alatt; ha ilyen nincs,
                // akkor a legmagasabb (úgyis hibás) mintahelyek.
                var busters = Array(offsets.filter { states[$0] == .ok && $0 < lowGood }.prefix(8))
                if busters.isEmpty { busters = Array(offsets.suffix(4)) }
                let steps = max(1, Int(log2(Double(max(hi - lo, UInt64(b))) / Double(b)).rounded(.up)))
                var step = 0
                sink(.log(L("Hibás terület a lemez végén – a valós kapacitás határának keresése…")))
                while hi > lo, hi - lo > UInt64(b), step < 24 {
                    step += 1
                    sink(.progress(JobProgress(phase: L("A valós kapacitás határának keresése"), fraction: 0.68 + 0.10 * Double(step) / Double(steps + 1))))
                    let mid = (lo + (hi - lo) / 2) / UInt64(b) * UInt64(b)
                    // A próbablokk nem lóghat bele a már ismert (rossz) mintahelybe.
                    if mid < lo || mid + UInt64(b) > hi { break }
                    if try blockHolds(mid, busters: busters) {
                        lo = mid + UInt64(b)
                    } else {
                        hi = mid
                    }
                }
                return (lo, max(hi > lo ? hi - lo : 0, UInt64(b)))
            }

            let bad = offsets.filter(isBad)
            if bad.isEmpty {
                analysis = (.genuine, size, 0, nil)
            } else {
                // Körbeforduló címzés: a magasabb cím egy alacsonyabb cím adatát adja vissza.
                var wrap: UInt64?
                for o in offsets {
                    if case .alias(let src)? = states[o], o > src {
                        let d = o - src
                        wrap = min(wrap ?? d, d)
                    }
                }
                let limit = wrap ?? size
                let below = offsets.filter { $0 < limit }
                let badBelow = below.filter(isBad)
                if let wrap, badBelow.isEmpty {
                    analysis = (.fakeWrap, wrap, UInt64(b), wrap)
                } else if let firstBad = badBelow.first ?? bad.first {
                    let tail = below.filter { $0 >= firstBad }
                    let tailBad = tail.filter(isBad).count
                    let scattered = wrap == nil && tail.count >= 4 && Double(tailBad) < Double(tail.count) * 0.9
                    if scattered {
                        // Hibás blokkok jó blokkok között: nem tiszta kapacitáshamisítás.
                        analysis = (.damaged, size, 0, nil)
                        notes.append(L("A hibás minták nem összefüggően a lemez végén vannak – ez inkább hibás (elhasználódott) tárolóra utal."))
                    } else {
                        let lastGood = below.filter { $0 < firstBad && !isBad($0) }.last
                        let r = try bisect(lowGood: lastGood.map { $0 + UInt64(b) } ?? 0, highBad: firstBad)
                        analysis = (wrap != nil ? .fakeWrap : .fakeLimbo, r.real, r.precision, wrap)
                    }
                } else {
                    analysis = (.damaged, size, 0, nil)
                }
            }
        } catch {
            // Megszakítás vagy hiba: amit felülírtunk, azt mindenképp visszaállítjuk.
            if !written.isEmpty {
                sink(.log(L("Megszakítva – az eredeti adatok visszaállítása…")))
                let failures = restoreAll(aborted: true)
                if failures > 0 {
                    // Ezt a felhasználónak tudnia kell: a mintahelyeken lévő fájlok sérülhettek.
                    let warning = L("FIGYELEM: \(failures) mintahelyen (egyenként \(Fmt.bytes(UInt64(b)))) az eredeti adatot nem sikerült visszaállítani, ezért a lemez egyes fájljai sérülhettek. (Hamis vagy hibás tárolónál ez várható.)")
                    sink(.log(warning))
                    if error is JobCancelled { throw JobCancelled(note: warning) }
                    throw JobError("\(error) \(warning)")
                }
            }
            throw error
        }

        // 5. Visszaállítás
        let failures = restoreAll(aborted: false)
        if let wrap = analysis.wrap {
            // A modulus feletti címek ugyanarra a fizikai területre mutatnak: akkor is hamisak,
            // ha a saját adatukat adták vissza (mert épp senki nem írta felül őket).
            for o in offsets where o >= wrap && states[o] == .ok { states[o] = .alias(o % wrap) }
        } else if analysis.verdict == .fakeLimbo {
            if !offsets.contains(where: { states[$0] == .ok }) {
                notes.append(L("Egyetlen mintahely sem őrizte meg az adatot – az eszköz írásvédett, hibás, vagy a valós kapacitása elenyésző."))
            }
        }
        if analysis.verdict == .damaged {
            notes.append(L("A hibás mintahelyeken (egyenként \(Fmt.bytes(UInt64(b)))) az eredeti adat is sérülhetett – a fontos fájlokat mentsd le a lemezről."))
        }
        if failures > 0 {
            notes.append(L("\(failures) mintahelyen nem sikerült az eredeti adatot visszaállítani."))
        }
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return ProbeResult(
            announced: size,
            estimatedReal: analysis.real,
            precision: analysis.precision,
            verdict: analysis.verdict,
            samples: offsets.map { ProbeSample(offset: $0, state: states[$0] ?? .pending) },
            wrapModulus: analysis.wrap,
            bytesWritten: bytesWritten,
            restored: failures == 0,
            restoreFailures: failures,
            readSpeed: readSpeed,
            writeSpeed: writeSpeed,
            duration: monotonicNow() - started,
            notes: notes
        )
    }
}

/// Kis, determinisztikus álvéletlen-generátor (reprodukálható mintahelyekhez).
struct SplitMix {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
