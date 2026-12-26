import Foundation

struct SurfaceResult {
    var announced: UInt64
    var destructive: Bool
    var okBytes: UInt64 = 0
    var aliasBytes: UInt64 = 0        // más cím adata jött vissza
    var emptyBytes: UInt64 = 0        // üres (elveszett) adat
    var corruptBytes: UInt64 = 0      // sérült adat
    var writeErrorBytes: UInt64 = 0
    var readErrorBytes: UInt64 = 0
    var firstErrorOffset: UInt64?
    var writeSpeed: Double = 0
    var readSpeed: Double = 0
    var writeSeries: [SpeedSample] = []
    var readSeries: [SpeedSample] = []
    var cells: [UInt8] = []
    var duration: TimeInterval = 0
    var notes: [String] = []

    /// A legalacsonyabb hibás cím megjegyzése.
    mutating func noteError(at offset: UInt64) {
        firstErrorOffset = min(firstErrorOffset ?? offset, offset)
    }

    var lostBytes: UInt64 { aliasBytes + emptyBytes + corruptBytes + writeErrorBytes + readErrorBytes }
    var isPerfect: Bool { lostBytes == 0 }
    /// Hamis kapacitás gyanúja: a hibás rész számottevő, és jellemzően elveszett / idegen adat.
    var looksFake: Bool {
        // Csak az elveszett vagy más helyről visszajövő adat utal hamisításra; a puszta I/O hiba nem.
        let vanished = aliasBytes + emptyBytes
        return destructive && Double(vanished) > Double(announced) * 0.02 && vanished >= corruptBytes
    }
}

/// Teljes felületteszt: a lemez minden bájtját végigírja egyedi mintával, majd mindent visszaolvas és ellenőriz.
/// Ez a legmegbízhatóbb kapacitásteszt – cserébe minden adat elvész és a lemez méretétől függően sokáig tart.
enum SurfaceTest {
    static let cellCount = 400

    static func writeVerify(device: BlockDevice, control: JobControl, sink: @escaping JobSink) throws -> SurfaceResult {
        let started = monotonicNow()
        let size = device.size
        guard size >= MiB else { throw JobError(L("Az eszköz túl kicsi a teszthez.")) }
        var result = SurfaceResult(announced: size, destructive: true)
        let chunk = chunkSize(for: device)
        let buf = AlignedBuffer(size: chunk)
        let scratch = AlignedBuffer(size: chunk)
        let seed = UInt64.random(in: 1...UInt64.max)

        let map = CellMap(size: size, sink: sink)
        let mark = map.mark

        // 1. Írás
        sink(.log(L("Teljes felületteszt: \(Fmt.bytes(size)) végigírása.")))
        let meter = Meter(total: size, phase: L("Írás (1/2)"), base: 0, span: 0.5, remainingFactor: 0.6, sink: sink)
        var series = SeriesBuilder(name: "write", total: size, sink: sink)
        var failedWrites: [Range<UInt64>] = []
        var consecutiveErrors = 0
        var offset: UInt64 = 0
        var wroteOK: UInt64 = 0
        var ioSeconds = 0.0
        while offset < size {
            try control.check()
            let n = Int(min(UInt64(chunk), size - offset))
            Pattern.fillParallel(buf.ptr, count: n, offset: offset, seed: seed)
            let t0 = monotonicNow()
            do {
                try device.write(at: offset, from: buf.ptr, count: n)
                consecutiveErrors = 0
                wroteOK += UInt64(n)
                mark(offset, n, CellState.written)
                series.add(offset: offset, bytes: n, seconds: monotonicNow() - t0)
            } catch let e as DiskIOError {
                if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben (\(Fmt.bytes(offset))-nál).")) }
                let failed = try failedParts(n, refine: consecutiveErrors < 2, blockSize: device.blockSize, control: control) { p, m in
                    try device.write(at: offset + UInt64(p), from: buf.ptr + p, count: m)
                }
                let failedBytes = failed.reduce(0) { $0 + $1.count }
                for r in failed {
                    let lo = offset + UInt64(r.lowerBound), hi = offset + UInt64(r.upperBound)
                    if let last = failedWrites.last, last.upperBound == lo {
                        failedWrites[failedWrites.count - 1] = last.lowerBound..<hi
                    } else {
                        failedWrites.append(lo..<hi)
                    }
                }
                wroteOK += UInt64(n - failedBytes)
                result.writeErrorBytes += UInt64(failedBytes)
                if let first = failed.first { result.noteError(at: offset + UInt64(first.lowerBound)) }
                mark(offset, n, failed.isEmpty ? CellState.written : CellState.ioError)
                consecutiveErrors = failedBytes < n ? 0 : consecutiveErrors + 1
                if consecutiveErrors >= 64 {
                    throw JobError(L("Az eszköz sorozatosan írási hibát ad (\(Fmt.bytes(offset))-nál) – a teszt leállt. \(e)"))
                }
            }
            ioSeconds += monotonicNow() - t0
            meter.add(n)
            offset += UInt64(n)
        }
        let f0 = monotonicNow()
        device.flush()
        ioSeconds += monotonicNow() - f0
        meter.finish()
        result.writeSeries = series.finish()
        result.writeSpeed = Double(wroteOK) / max(ioSeconds, 0.001)
        sink(.partial(key: "writeSpeed", value: result.writeSpeed))

        // 2. Visszaolvasás és ellenőrzés
        try verifyPass(device: device, seed: seed, chunk: chunk, buf: buf, scratch: scratch, failedWrites: failedWrites, control: control,
                       phase: L("Visszaolvasás és ellenőrzés (2/2)"), base: 0.5, span: 0.5,
                       result: &result, mark: mark, sink: sink)
        result.cells = map.cells
        result.duration = monotonicNow() - started
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return result
    }

    /// Csak olvasó felületvizsgálat: nem ír semmit, az olvasási hibákat és a sebességet méri.
    static func readScan(device: BlockDevice, control: JobControl, sink: @escaping JobSink) throws -> SurfaceResult {
        let started = monotonicNow()
        let size = device.size
        guard size >= MiB else { throw JobError(L("Az eszköz túl kicsi a teszthez.")) }
        var result = SurfaceResult(announced: size, destructive: false)
        let chunk = chunkSize(for: device)
        let buf = AlignedBuffer(size: chunk)
        let map = CellMap(size: size, sink: sink)
        let mark = map.mark
        sink(.log(L("Felületolvasás: \(Fmt.bytes(size)) végigolvasása (az adatok nem változnak).")))
        let meter = Meter(total: size, phase: L("Felület olvasása"), base: 0, span: 1, sink: sink)
        var series = SeriesBuilder(name: "read", total: size, sink: sink)
        var offset: UInt64 = 0
        var consecutiveErrors = 0
        while offset < size {
            try control.check()
            let n = Int(min(UInt64(chunk), size - offset))
            let t0 = monotonicNow()
            do {
                try device.read(at: offset, into: buf.ptr, count: n)
                consecutiveErrors = 0
                result.okBytes += UInt64(n)
                mark(offset, n, CellState.ok)
                series.add(offset: offset, bytes: n, seconds: monotonicNow() - t0)
            } catch let e as DiskIOError {
                if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben (\(Fmt.bytes(offset))-nál).")) }
                let failed = try failedParts(n, refine: consecutiveErrors < 2, blockSize: device.blockSize, control: control) { p, m in
                    try device.read(at: offset + UInt64(p), into: buf.ptr, count: m)
                }
                let failedBytes = failed.reduce(0) { $0 + $1.count }
                result.okBytes += UInt64(n - failedBytes)
                result.readErrorBytes += UInt64(failedBytes)
                if let first = failed.first { result.noteError(at: offset + UInt64(first.lowerBound)) }
                mark(offset, n, failed.isEmpty ? CellState.ok : CellState.ioError)
                consecutiveErrors = failedBytes < n ? 0 : consecutiveErrors + 1
                if consecutiveErrors >= 64 {
                    throw JobError(L("Az eszköz sorozatosan olvasási hibát ad (\(Fmt.bytes(offset))-nál) – a teszt leállt."))
                }
            }
            meter.add(n)
            offset += UInt64(n)
        }
        meter.finish()
        result.readSeries = series.finish()
        result.readSpeed = meter.average
        result.cells = map.cells
        result.duration = monotonicNow() - started
        sink(.partial(key: "readSpeed", value: result.readSpeed))
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return result
    }

    private static func chunkSize(for device: BlockDevice) -> Int {
        var chunk = 4 * Int(MiB)
        while UInt64(chunk) * 64 > device.size, chunk > 65536 { chunk /= 2 }
        return max(chunk / device.blockSize * device.blockSize, device.blockSize)
    }

    /// Egy hibát adó darab pontosítása: 64 kB-os részletekben megismétli a műveletet, és a tényleg hibás részek
    /// (darabon belüli) tartományait adja vissza. `refine: false` esetén az egész darab hibásnak számít – sorozatos
    /// hibánál a részletezés már csak az időt húzná, mert minden hibás kérés másodpercekig tarthat.
    static func failedParts(_ n: Int, refine: Bool = true, blockSize: Int, control: JobControl,
                            _ io: (Int, Int) throws -> Void) throws -> [Range<Int>] {
        guard refine else { return [0..<n] }
        let piece = max(blockSize, 64 * 1024)
        var out: [Range<Int>] = []
        var p = 0
        while p < n {
            try control.check()
            let m = min(piece, n - p)
            do {
                try io(p, m)
            } catch let e as DiskIOError {
                if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a művelet közben.")) }
                if let last = out.last, last.upperBound == p {
                    out[out.count - 1] = last.lowerBound..<(p + m)
                } else {
                    out.append(p..<(p + m))
                }
            }
            p += m
        }
        return out
    }

    /// `failedWrites`: az írási fázisban már hibásnak számolt tartományok (növekvő sorrendben) – ezeket itt kihagyjuk,
    /// hogy ugyanaz a terület ne számítson kétszer.
    private static func verifyPass(device: BlockDevice, seed: UInt64, chunk: Int, buf: AlignedBuffer, scratch: AlignedBuffer,
                                   failedWrites: [Range<UInt64>], control: JobControl, phase: String, base: Double, span: Double,
                                   result: inout SurfaceResult, mark: (UInt64, Int, UInt8) -> Void, sink: @escaping JobSink) throws {
        let size = device.size
        let meter = Meter(total: size, phase: phase, base: base, span: span, sink: sink)
        var series = SeriesBuilder(name: "read", total: size, sink: sink)
        var offset: UInt64 = 0
        var consecutiveErrors = 0
        var ioSeconds = 0.0
        var readOK: UInt64 = 0
        var nextFailed = 0

        func account(_ v: Pattern.Verdict, at o: UInt64) {
            result.okBytes += UInt64(v.okSectors) * 512
            result.aliasBytes += UInt64(v.aliasSectors) * 512
            result.emptyBytes += UInt64(v.emptySectors) * 512
            result.corruptBytes += UInt64(v.corruptSectors) * 512
            if !v.allOK { result.noteError(at: v.firstBadOffset ?? o) }
        }

        /// A tartomány azon részei, amelyekre az írás sikerült (hibátlan lemezen mindig az egész).
        func writtenSegments(_ lo: UInt64, _ hi: UInt64) -> [Range<UInt64>] {
            while nextFailed < failedWrites.count, failedWrites[nextFailed].upperBound <= lo { nextFailed += 1 }
            var out: [Range<UInt64>] = []
            var cursor = lo
            var i = nextFailed
            while i < failedWrites.count, failedWrites[i].lowerBound < hi {
                if failedWrites[i].lowerBound > cursor { out.append(cursor..<failedWrites[i].lowerBound) }
                cursor = max(cursor, failedWrites[i].upperBound)
                i += 1
            }
            if cursor < hi { out.append(cursor..<hi) }
            return out
        }

        while offset < size {
            try control.check()
            let n = Int(min(UInt64(chunk), size - offset))
            var state = CellState.ok
            var readBytes = 0
            var triedBytes = 0
            for segment in writtenSegments(offset, offset + UInt64(n)) {
                let o = segment.lowerBound
                let count = Int(segment.upperBound - o)
                triedBytes += count
                let t0 = monotonicNow()
                do {
                    try device.read(at: o, into: buf.ptr, count: count)
                    let seconds = monotonicNow() - t0
                    ioSeconds += seconds
                    readBytes += count
                    series.add(offset: o, bytes: count, seconds: seconds)
                    let v = Pattern.verifyParallel(buf.ptr, count: count, offset: o, seed: seed, scratch: scratch.ptr)
                    account(v, at: o)
                    if !v.allOK { state = max(state, CellState.bad) }
                } catch let e as DiskIOError {
                    if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben (\(Fmt.bytes(o))-nál).")) }
                    let failed = try failedParts(count, refine: consecutiveErrors < 2, blockSize: device.blockSize, control: control) { p, m in
                        try device.read(at: o + UInt64(p), into: buf.ptr, count: m)
                        let v = Pattern.verify(buf.ptr, count: m, offset: o + UInt64(p), seed: seed, scratch: scratch.ptr)
                        account(v, at: o + UInt64(p))
                        if !v.allOK { state = max(state, CellState.bad) }
                    }
                    ioSeconds += monotonicNow() - t0
                    let failedBytes = failed.reduce(0) { $0 + $1.count }
                    readBytes += count - failedBytes
                    result.readErrorBytes += UInt64(failedBytes)
                    if let first = failed.first {
                        result.noteError(at: o + UInt64(first.lowerBound))
                        state = CellState.ioError
                    }
                }
            }
            if triedBytes > 0 {
                mark(offset, n, state)
                consecutiveErrors = readBytes > 0 ? 0 : consecutiveErrors + 1
                if consecutiveErrors >= 64 {
                    throw JobError(L("Az eszköz sorozatosan olvasási hibát ad (\(Fmt.bytes(offset))-nál) – a teszt leállt."))
                }
            }
            readOK += UInt64(readBytes)
            meter.add(n)
            offset += UInt64(n)
        }
        meter.finish()
        result.readSeries = series.finish()
        result.readSpeed = Double(readOK) / max(ioSeconds, 0.001)
        sink(.partial(key: "readSpeed", value: result.readSpeed))
    }
}

/// A felületi térkép cellái (a lemez címtartománya egyenlő szakaszokra bontva).
final class CellMap {
    private(set) var cells: [UInt8]
    private let size: UInt64
    private let sink: JobSink

    init(size: UInt64, count: Int = SurfaceTest.cellCount, sink: @escaping JobSink) {
        cells = [UInt8](repeating: CellState.untested, count: count)
        self.size = max(size, 1)
        self.sink = sink
    }

    /// A cella állapota csak „rosszabb” irányba változik (jó → hibás), kivéve az írt → jó átmenetet.
    func mark(_ offset: UInt64, _ length: Int, _ state: UInt8) {
        let n = Double(cells.count)
        let first = min(cells.count - 1, Int(Double(offset) / Double(size) * n))
        let lastByte = offset + UInt64(max(length, 1)) - 1
        let last = min(cells.count - 1, max(first, Int(Double(lastByte) / Double(size) * n)))
        for c in first...last where state > cells[c] {
            cells[c] = state
            sink(.cell(index: c, state: state))
        }
    }
}

/// Sebességgörbe készítése: a teljes tartományt ~200 szakaszra bontja, és szakaszonként átlagol.
struct SeriesBuilder {
    private let name: String
    private let total: UInt64
    private let sink: JobSink
    private let buckets = 200
    private var current = -1
    private var bytes = 0
    private var seconds = 0.0
    private var startOffset: UInt64 = 0
    private var samples: [SpeedSample] = []

    init(name: String, total: UInt64, sink: @escaping JobSink) {
        self.name = name
        self.total = max(total, 1)
        self.sink = sink
    }

    mutating func add(offset: UInt64, bytes n: Int, seconds s: Double) {
        let b = min(buckets - 1, Int(Double(offset) / Double(total) * Double(buckets)))
        if b != current {
            close()
            current = b
            startOffset = offset
        }
        bytes += n
        seconds += s
    }

    private mutating func close() {
        guard current >= 0, bytes > 0, seconds > 0 else { return }
        let sample = SpeedSample(x: Double(startOffset), speed: Double(bytes) / seconds)
        samples.append(sample)
        sink(.speedSample(series: name, sample))
        bytes = 0
        seconds = 0
    }

    mutating func finish() -> [SpeedSample] {
        close()
        current = -1
        return samples
    }
}
