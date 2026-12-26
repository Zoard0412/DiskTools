import Foundation

struct SpeedResult {
    enum Mode { case file, raw }

    var mode: Mode
    var target: String
    var testBytes: UInt64 = 0
    var seqWrite: Double?            // bájt/mp
    var seqRead: Double?
    var rndWrite: Double?
    var rndRead: Double?
    var rndWriteIOPS: Double?
    var rndReadIOPS: Double?
    var series: [String: [SpeedSample]] = [:]
    var duration: TimeInterval = 0
    var date = Date()
    var notes: [String] = []
}

/// Sebességmérés. Kétféle módon:
///  • kötetre (fájlon keresztül): egy ideiglenes tesztfájlt ír és olvas – nem kell hozzá rendszergazdai jog;
///  • nyers eszközre: közvetlenül a lemezt olvassa, az írást pedig „helyben újraírással” méri
///    (kiolvas egy blokkot, majd ugyanazt visszaírja), így az adatok nem vesznek el.
enum SpeedTest {
    static let fileName = ".DiskTools-sebessegteszt.tmp"
    static let randomBlock = 4096
    /// A szekvenciális mérés egy kérésének mérete.
    static let sequentialChunk = 4 << 20
    /// A véletlen 4K szakaszok időkorlátja (az önteszt rövidebbre veszi).
    static var randomSeconds = 6.0

    // MARK: - Kötet (fájl)

    static func runFile(volumePath: String, sizeBytes: UInt64, control: JobControl, sink: @escaping JobSink) throws -> SpeedResult {
        let started = monotonicNow()
        var result = SpeedResult(mode: .file, target: volumePath)
        var s = statfs()
        guard statfs(volumePath, &s) == 0 else { throw JobError(L("Nem kérdezhető le a kötet szabad helye.")) }
        let free = UInt64(s.f_bavail) * UInt64(s.f_bsize)
        // A FAT32 egy fájlban legfeljebb 4 GB-ot tud tárolni.
        let kind = withUnsafeBytes(of: s.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        var size = min(sizeBytes, free / 10 * 8)
        if kind == "msdos" { size = min(size, 4 * GiB - MiB) }
        size = size / MiB * MiB
        guard size >= 8 * MiB else { throw JobError(L("Nincs elég szabad hely a sebességteszthez (\(Fmt.bytes(free)) szabad).")) }
        if size < sizeBytes, sizeBytes - size > MiB {
            result.notes.append(L("A tesztméret a szabad hely miatt \(Fmt.bytes(size)) lett."))
        }
        result.testBytes = size
        let path = (volumePath as NSString).appendingPathComponent(fileName)
        unlink(path)
        let fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw JobError(L("Nem hozható létre tesztfájl a köteten: \(String(cString: strerror(errno))). Ha a macOS engedélyt kért a kötet eléréséhez, engedélyezd, majd próbáld újra."))
        }
        defer {
            close(fd)
            unlink(path)
        }
        _ = fcntl(fd, F_NOCACHE, 1)

        let chunk = sequentialChunk
        let seed = UInt64.random(in: 1...UInt64.max)
        // A kiírandó (tömöríthetetlen) adat előre elkészül, hogy a mérésbe ne számítson bele az előállítása.
        let variants = 4
        let buf = AlignedBuffer(size: chunk * variants)
        Pattern.fillParallel(buf.ptr, count: chunk * variants, offset: 0, seed: seed)

        // 1. Szekvenciális írás
        sink(.stage("seqWrite"))
        var meter = Meter(total: size, phase: L("Szekvenciális írás"), base: 0, span: 0.35, sink: sink)
        var series = TimeSeries(name: "seqWrite", sink: sink)
        var t0 = monotonicNow()
        var offset: UInt64 = 0
        while offset < size {
            try control.check()
            let n = Int(min(UInt64(chunk), size - offset))
            let w0 = monotonicNow()
            try fullWrite(fd, buf.ptr + Int(offset / UInt64(chunk)) % variants * chunk, n, offset)
            series.add(bytes: n, seconds: monotonicNow() - w0, position: Double(offset))
            offset += UInt64(n)
            meter.add(n)
        }
        _ = fcntl(fd, F_FULLFSYNC)
        result.seqWrite = Double(size) / max(monotonicNow() - t0, 0.001)
        result.series["seqWrite"] = series.finish()
        sink(.partial(key: "seqWrite", value: result.seqWrite!))

        // 2. Szekvenciális olvasás
        sink(.stage("seqRead"))
        meter = Meter(total: size, phase: L("Szekvenciális olvasás"), base: 0.35, span: 0.25, sink: sink)
        series = TimeSeries(name: "seqRead", sink: sink)
        t0 = monotonicNow()
        offset = 0
        while offset < size {
            try control.check()
            let n = Int(min(UInt64(chunk), size - offset))
            let r0 = monotonicNow()
            try fullRead(fd, buf.ptr, n, offset)
            series.add(bytes: n, seconds: monotonicNow() - r0, position: Double(offset))
            offset += UInt64(n)
            meter.add(n)
        }
        result.seqRead = Double(size) / max(monotonicNow() - t0, 0.001)
        result.series["seqRead"] = series.finish()
        sink(.partial(key: "seqRead", value: result.seqRead!))

        // 3. Véletlen 4K írás
        let blocks = size / UInt64(randomBlock)
        var rng = SplitMix(seed: seed)
        sink(.stage("rndWrite"))
        sink(.progress(JobProgress(phase: L("Véletlen 4K írás"), fraction: 0.60)))
        Pattern.fill(buf.ptr, count: randomBlock * 8, offset: 0, seed: seed &+ 1)
        var ops = 0
        t0 = monotonicNow()
        while monotonicNow() - t0 < randomSeconds, ops < 100_000 {
            try control.check()
            let o = (rng.next() % blocks) * UInt64(randomBlock)
            try fullWrite(fd, buf.ptr + (ops % 8) * randomBlock, randomBlock, o)
            ops += 1
            if ops % 16 == 0 {
                sink(.progress(JobProgress(phase: L("Véletlen 4K írás"), fraction: 0.60 + 0.2 * min(1, (monotonicNow() - t0) / randomSeconds))))
            }
        }
        _ = fcntl(fd, F_FULLFSYNC)
        var elapsed = max(monotonicNow() - t0, 0.001)
        result.rndWriteIOPS = Double(ops) / elapsed
        result.rndWrite = Double(ops * randomBlock) / elapsed
        sink(.partial(key: "rndWrite", value: result.rndWrite!))

        // 4. Véletlen 4K olvasás
        sink(.stage("rndRead"))
        sink(.progress(JobProgress(phase: L("Véletlen 4K olvasás"), fraction: 0.80)))
        ops = 0
        t0 = monotonicNow()
        while monotonicNow() - t0 < randomSeconds, ops < 200_000 {
            try control.check()
            let o = (rng.next() % blocks) * UInt64(randomBlock)
            try fullRead(fd, buf.ptr, randomBlock, o)
            ops += 1
            if ops % 32 == 0 {
                sink(.progress(JobProgress(phase: L("Véletlen 4K olvasás"), fraction: 0.80 + 0.2 * min(1, (monotonicNow() - t0) / randomSeconds))))
            }
        }
        elapsed = max(monotonicNow() - t0, 0.001)
        result.rndReadIOPS = Double(ops) / elapsed
        result.rndRead = Double(ops * randomBlock) / elapsed
        sink(.partial(key: "rndRead", value: result.rndRead!))

        result.duration = monotonicNow() - started
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return result
    }

    // MARK: - Nyers eszköz

    /// `withWrite`: az írási sebességet is méri helyben újraírással (ehhez írható megnyitás és leválasztott kötetek kellenek).
    static func runRaw(device: BlockDevice, withWrite: Bool, control: JobControl, sink: @escaping JobSink) throws -> SpeedResult {
        let started = monotonicNow()
        var result = SpeedResult(mode: .raw, target: device.label)
        let size = device.size
        guard size >= 64 * MiB else { throw JobError(L("Az eszköz túl kicsi a sebességteszthez.")) }
        // Mintaterületek a lemez teljes hosszában: így a sebesség a pozíció függvényében is látszik.
        let regions = 24
        var regionBytes = 16 * MiB
        while regionBytes * UInt64(regions) > size / 2, regionBytes > MiB { regionBytes /= 2 }
        let chunk = min(sequentialChunk, Int(regionBytes))
        let buf = AlignedBuffer(size: chunk)
        let stride = (size - regionBytes) / UInt64(regions - 1)
        let align = UInt64(max(device.blockSize, 4096))
        let starts = (0..<regions).map { UInt64($0) * stride / align * align }
        let total = regionBytes * UInt64(regions)
        result.testBytes = total
        let spanRead = withWrite ? 0.25 : 0.6

        // 1. Szekvenciális olvasás
        sink(.stage("seqRead"))
        var meter = Meter(total: total, phase: L("Szekvenciális olvasás"), base: 0, span: spanRead, sink: sink)
        var readSamples: [SpeedSample] = []
        var seconds = 0.0
        for start in starts {
            var o = start
            var regionSeconds = 0.0
            while o < start + regionBytes {
                try control.check()
                let t0 = monotonicNow()
                try wrap { try device.read(at: o, into: buf.ptr, count: chunk) }
                regionSeconds += monotonicNow() - t0
                o += UInt64(chunk)
                meter.add(chunk)
            }
            seconds += regionSeconds
            let sample = SpeedSample(x: Double(start), speed: Double(regionBytes) / max(regionSeconds, 1e-6))
            readSamples.append(sample)
            sink(.speedSample(series: "seqRead", sample))
        }
        result.seqRead = Double(total) / max(seconds, 0.001)
        result.series["seqRead"] = readSamples
        sink(.partial(key: "seqRead", value: result.seqRead!))

        // 2. Véletlen 4K olvasás
        var rng = SplitMix(seed: UInt64.random(in: 1...UInt64.max))
        let blocks = size / UInt64(randomBlock)
        let baseRnd = spanRead
        let spanRnd = withWrite ? 0.2 : 0.4
        var ops = 0
        var t0 = monotonicNow()
        sink(.stage("rndRead"))
        sink(.progress(JobProgress(phase: L("Véletlen 4K olvasás"), fraction: baseRnd)))
        while monotonicNow() - t0 < randomSeconds, ops < 200_000 {
            try control.check()
            let o = (rng.next() % blocks) * UInt64(randomBlock)
            try wrap { try device.read(at: o, into: buf.ptr, count: randomBlock) }
            ops += 1
            if ops % 32 == 0 {
                sink(.progress(JobProgress(phase: L("Véletlen 4K olvasás"), fraction: baseRnd + spanRnd * min(1, (monotonicNow() - t0) / randomSeconds))))
            }
        }
        var elapsed = max(monotonicNow() - t0, 0.001)
        result.rndReadIOPS = Double(ops) / elapsed
        result.rndRead = Double(ops * randomBlock) / elapsed
        sink(.partial(key: "rndRead", value: result.rndRead!))

        if withWrite {
            // 3. Szekvenciális írás helyben újraírással: kiolvas (nem mérjük), majd ugyanazt visszaírja (mérjük).
            let writeRegions = 8
            let wStride = max(1, regions / writeRegions)
            let wStarts = Swift.stride(from: 0, to: regions, by: wStride).map { starts[$0] }
            let wTotal = regionBytes * UInt64(wStarts.count)
            sink(.stage("seqWrite"))
            meter = Meter(total: wTotal, phase: L("Szekvenciális írás (adatmegőrző)"), base: 0.45, span: 0.35, sink: sink)
            let region = AlignedBuffer(size: Int(regionBytes))
            var writeSamples: [SpeedSample] = []
            seconds = 0
            for start in wStarts {
                try control.check()
                try wrap { try device.read(at: start, into: region.ptr, count: Int(regionBytes)) }
                var regionSeconds = 0.0
                var p = 0
                // Egy megkezdett területet mindig végigírunk (ugyanazzal az adattal), megszakításkor is.
                while p < Int(regionBytes) {
                    let w0 = monotonicNow()
                    try wrap { try device.write(at: start + UInt64(p), from: region.ptr + p, count: chunk) }
                    regionSeconds += monotonicNow() - w0
                    p += chunk
                    meter.add(chunk)
                }
                let f0 = monotonicNow()
                device.flush()
                regionSeconds += monotonicNow() - f0
                seconds += regionSeconds
                let sample = SpeedSample(x: Double(start), speed: Double(regionBytes) / max(regionSeconds, 1e-6))
                writeSamples.append(sample)
                sink(.speedSample(series: "seqWrite", sample))
            }
            result.seqWrite = Double(wTotal) / max(seconds, 0.001)
            result.series["seqWrite"] = writeSamples
            sink(.partial(key: "seqWrite", value: result.seqWrite!))

            // 4. Véletlen 4K írás helyben újraírással
            ops = 0
            var writeSeconds = 0.0
            t0 = monotonicNow()
            sink(.stage("rndWrite"))
            sink(.progress(JobProgress(phase: L("Véletlen 4K írás (adatmegőrző)"), fraction: 0.80)))
            while monotonicNow() - t0 < randomSeconds * 1.5, writeSeconds < randomSeconds, ops < 100_000 {
                try control.check()
                let o = (rng.next() % blocks) * UInt64(randomBlock)
                try wrap { try device.read(at: o, into: buf.ptr, count: randomBlock) }
                let w0 = monotonicNow()
                try wrap { try device.write(at: o, from: buf.ptr, count: randomBlock) }
                writeSeconds += monotonicNow() - w0
                ops += 1
                if ops % 8 == 0 {
                    sink(.progress(JobProgress(phase: L("Véletlen 4K írás (adatmegőrző)"), fraction: 0.80 + 0.2 * min(1, writeSeconds / randomSeconds))))
                }
            }
            let f0 = monotonicNow()
            device.flush()
            writeSeconds += monotonicNow() - f0
            elapsed = max(writeSeconds, 0.001)
            result.rndWriteIOPS = Double(ops) / elapsed
            result.rndWrite = Double(ops * randomBlock) / elapsed
            sink(.partial(key: "rndWrite", value: result.rndWrite!))
        }

        result.duration = monotonicNow() - started
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return result
    }

    // MARK: - Segédek

    private static func wrap(_ body: () throws -> Void) throws {
        do {
            try body()
        } catch let e as DiskIOError {
            if e.deviceGone { throw JobError(L("Az eszköz lecsatlakozott a teszt közben.")) }
            throw JobError(e.description)
        }
    }

    private static func fullWrite(_ fd: Int32, _ p: UnsafeRawPointer, _ count: Int, _ offset: UInt64) throws {
        var done = 0
        while done < count {
            let r = pwrite(fd, p + done, count - done, off_t(offset) + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                throw JobError(L("Írási hiba a tesztfájlban: \(String(cString: strerror(errno)))"))
            }
            if r == 0 { throw JobError(L("Írási hiba a tesztfájlban: a kötet nem fogad több adatot.")) }
            done += r
        }
    }

    private static func fullRead(_ fd: Int32, _ p: UnsafeMutableRawPointer, _ count: Int, _ offset: UInt64) throws {
        var done = 0
        while done < count {
            let r = pread(fd, p + done, count - done, off_t(offset) + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                throw JobError(L("Olvasási hiba a tesztfájlban: \(String(cString: strerror(errno)))"))
            }
            if r == 0 { throw JobError(L("A tesztfájl váratlanul véget ért.")) }
            done += r
        }
    }
}

/// Idő szerinti sebességgörbe: nagyjából 0,25 másodpercenként ad egy pontot (x = pozíció a tesztfájlban).
struct TimeSeries {
    private let name: String
    private let sink: JobSink
    private var bytes = 0
    private var seconds = 0.0
    private var startPosition = 0.0
    private var samples: [SpeedSample] = []

    init(name: String, sink: @escaping JobSink) {
        self.name = name
        self.sink = sink
    }

    mutating func add(bytes n: Int, seconds s: Double, position: Double) {
        if bytes == 0 { startPosition = position }
        bytes += n
        seconds += s
        if seconds >= 0.25 { close() }
    }

    private mutating func close() {
        guard bytes > 0, seconds > 0 else { return }
        let sample = SpeedSample(x: startPosition, speed: Double(bytes) / seconds)
        samples.append(sample)
        sink(.speedSample(series: name, sample))
        bytes = 0
        seconds = 0
    }

    mutating func finish() -> [SpeedSample] {
        close()
        return samples
    }
}
