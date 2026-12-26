import Foundation

struct FileFillResult {
    var volumePath: String
    var plannedBytes: UInt64 = 0
    var writtenBytes: UInt64 = 0
    var okBytes: UInt64 = 0
    var aliasBytes: UInt64 = 0
    var emptyBytes: UInt64 = 0
    var corruptBytes: UInt64 = 0
    var readErrorBytes: UInt64 = 0
    var missingBytes: UInt64 = 0      // a fájl rövidebb lett, mint amennyit kiírtunk
    var firstErrorOffset: UInt64?
    var writeSpeed: Double = 0
    var readSpeed: Double = 0
    var writeSeries: [SpeedSample] = []
    var readSeries: [SpeedSample] = []
    var cells: [UInt8] = []
    var fileCount = 0
    var remounted = false
    var duration: TimeInterval = 0
    var notes: [String] = []

    var lostBytes: UInt64 { aliasBytes + emptyBytes + corruptBytes + readErrorBytes + missingBytes }
    var isPerfect: Bool { writtenBytes > 0 && lostBytes == 0 }
}

/// Fájlalapú kapacitásteszt (a H2testw elvén): a kötet szabad helyét tesztfájlokkal tölti fel, majd
/// mindent visszaolvas és ellenőriz. A meglévő fájlokhoz nem nyúl, és nem kell hozzá rendszergazdai jog.
enum FileFillTest {
    static let folderName = "DiskTools-teszt.tmp"
    static let fileSize: UInt64 = 1 << 30   // 1 GiB (FAT32 alatt is biztonságos)

    static func run(volumePath: String, bsdName: String?, limitBytes: UInt64?, remount: Bool,
                    control: JobControl, sink: @escaping JobSink) throws -> FileFillResult {
        let started = monotonicNow()
        var result = FileFillResult(volumePath: volumePath)
        var root = volumePath
        let fm = FileManager.default
        var dir = (root as NSString).appendingPathComponent(folderName)

        // Korábbi, félbeszakadt teszt maradványainak eltávolítása (ez a mappa csak a miénk).
        if fm.fileExists(atPath: dir) { try? fm.removeItem(atPath: dir) }
        do {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: false)
        } catch {
            throw JobError(L("Nem írható a kötet (\(volumePath)): \(error.localizedDescription). Ha a macOS engedélyt kért a cserélhető kötet eléréséhez, engedélyezd, majd próbáld újra."))
        }
        var cleanedUp = false
        func cleanup() {
            guard !cleanedUp else { return }
            cleanedUp = true
            try? fm.removeItem(atPath: dir)
        }
        defer { cleanup() }

        var s = statfs()
        guard statfs(root, &s) == 0 else { throw JobError(L("Nem kérdezhető le a kötet szabad helye.")) }
        let free = UInt64(s.f_bavail) * UInt64(s.f_bsize)
        // Kis tartalék marad a fájlrendszer saját adminisztrációjának.
        let reserve = min(max(free / 500, 2 * MiB), 64 * MiB)
        var target = free > reserve ? free - reserve : 0
        if let limitBytes { target = min(target, limitBytes) }
        target = target / MiB * MiB
        guard target >= 4 * MiB else { throw JobError(L("Nincs elég szabad hely a kötetben a teszthez (\(Fmt.bytes(free)) szabad).")) }
        result.plannedBytes = target
        sink(.log(L("Fájlalapú teszt: \(Fmt.bytes(target)) kiírása a szabad helyre (\(volumePath)).")))

        let chunk = 4 * Int(MiB)
        let buf = AlignedBuffer(size: chunk)
        let scratch = AlignedBuffer(size: chunk)
        let seed = UInt64.random(in: 1...UInt64.max)
        let map = CellMap(size: target, sink: sink)

        func filePath(_ index: Int) -> String {
            (dir as NSString).appendingPathComponent(String(format: "teszt-%04d.dat", index + 1))
        }

        // 1. Írás
        var fileLengths: [UInt64] = []
        var meter = Meter(total: target, phase: L("Írás (1/2)"), base: 0, span: 0.5, remainingFactor: 0.6, sink: sink)
        var series = SeriesBuilder(name: "write", total: target, sink: sink)
        let writeStart = monotonicNow()
        var global: UInt64 = 0
        var diskFull = false
        do {
            while global < target, !diskFull {
                let index = fileLengths.count
                let fd = open(filePath(index), O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                guard fd >= 0 else {
                    if errno == ENOSPC, index > 0 { break }
                    throw JobError(L("Nem hozható létre tesztfájl: \(String(cString: strerror(errno)))"))
                }
                _ = fcntl(fd, F_NOCACHE, 1)
                var inFile: UInt64 = 0
                let thisFile = min(fileSize, target - global)
                defer { close(fd) }
                while inFile < thisFile {
                    if control.isCancelled { throw JobCancelled() }
                    let n = Int(min(UInt64(chunk), thisFile - inFile))
                    Pattern.fill(buf.ptr, count: n, offset: global, seed: seed)
                    let t0 = monotonicNow()
                    var done = 0
                    while done < n {
                        let r = pwrite(fd, buf.ptr + done, n - done, off_t(inFile) + off_t(done))
                        if r < 0 {
                            if errno == EINTR { continue }
                            if errno == ENOSPC { diskFull = true; break }
                            throw JobError(L("Írási hiba a tesztfájlban \(Fmt.bytes(global))-nál: \(String(cString: strerror(errno)))"))
                        }
                        if r == 0 { diskFull = true; break }
                        done += r
                    }
                    // Csak egész szektorokat számolunk kiírtnak.
                    let whole = done / 512 * 512
                    if whole > 0 {
                        series.add(offset: global, bytes: whole, seconds: monotonicNow() - t0)
                        map.mark(global, whole, CellState.written)
                        inFile += UInt64(whole)
                        global += UInt64(whole)
                        meter.add(whole)
                    }
                    if diskFull { break }
                }
                _ = fsync(fd)
                if diskFull { _ = ftruncate(fd, off_t(inFile)) }
                fileLengths.append(inFile)
            }
            if let lastIndex = fileLengths.indices.last {
                let fd = open(filePath(lastIndex), O_RDONLY)
                if fd >= 0 {
                    _ = fcntl(fd, F_FULLFSYNC)
                    close(fd)
                }
            }
        }
        meter.finish()
        result.writeSeries = series.finish()
        result.writtenBytes = global
        result.fileCount = fileLengths.count
        result.writeSpeed = Double(global) / max(monotonicNow() - writeStart, 0.001)
        sink(.partial(key: "writeSpeed", value: result.writeSpeed))
        if diskFull {
            result.notes.append(L("A kötet a tervezettnél hamarabb megtelt (\(Fmt.bytes(global)) fért rá)."))
        }
        guard global > 0 else { throw JobError(L("Egyetlen bájtot sem sikerült kiírni a kötetre.")) }

        // 2. Újracsatolás: így a visszaolvasás biztosan az eszközről jön, nem a rendszer gyorsítótárából.
        if remount, let bsdName {
            sink(.progress(JobProgress(phase: L("Kötet újracsatolása (gyorsítótár ürítése)"), fraction: 0.5)))
            let u = Shell.diskutil(["unmount", bsdName], timeout: 120)
            if u.ok {
                let m = Shell.diskutil(["mount", bsdName], timeout: 120)
                var newPath: String?
                for _ in 0..<40 {
                    if let p = (DiskInventory.describe(bsdName)["DAVolumePath"] as? URL)?.path { newPath = p; break }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                guard m.ok, let newPath else {
                    cleanedUp = true   // a kötet nem érhető el, nincs mit törölni
                    throw JobError(L("A kötetet az írás után nem sikerült újracsatolni: \(m.message). A tesztfájlok a „\(folderName)” mappában maradtak, kézzel törölhetők."))
                }
                root = newPath
                dir = (root as NSString).appendingPathComponent(folderName)
                result.remounted = true
            } else {
                result.notes.append(L("A kötetet nem sikerült leválasztani az ellenőrzés előtt (használatban van), ezért a visszaolvasás egy része a rendszer gyorsítótárából jöhetett."))
            }
        }

        // 3. Visszaolvasás és ellenőrzés
        meter = Meter(total: global, phase: L("Visszaolvasás és ellenőrzés (2/2)"), base: 0.5, span: 0.5, sink: sink)
        series = SeriesBuilder(name: "read", total: target, sink: sink)
        let readStart = monotonicNow()
        var base: UInt64 = 0
        for (index, length) in fileLengths.enumerated() {
            let fd = open(filePath(index), O_RDONLY)
            guard fd >= 0 else {
                result.missingBytes += length
                if result.firstErrorOffset == nil { result.firstErrorOffset = base }
                map.mark(base, Int(length), CellState.bad)
                meter.add(Int(length))
                base += length
                continue
            }
            _ = fcntl(fd, F_NOCACHE, 1)
            defer { close(fd) }
            var inFile: UInt64 = 0
            while inFile < length {
                if control.isCancelled { throw JobCancelled() }
                let n = Int(min(UInt64(chunk), length - inFile))
                let o = base + inFile
                let t0 = monotonicNow()
                var done = 0
                var failed = false
                while done < n {
                    let r = pread(fd, buf.ptr + done, n - done, off_t(inFile) + off_t(done))
                    if r < 0 {
                        if errno == EINTR { continue }
                        failed = true
                        break
                    }
                    if r == 0 { break }
                    done += r
                }
                let whole = done / 512 * 512
                if whole > 0 {
                    series.add(offset: o, bytes: whole, seconds: monotonicNow() - t0)
                    let v = Pattern.verify(buf.ptr, count: whole, offset: o, seed: seed, scratch: scratch.ptr)
                    result.okBytes += UInt64(v.okSectors) * 512
                    result.aliasBytes += UInt64(v.aliasSectors) * 512
                    result.emptyBytes += UInt64(v.emptySectors) * 512
                    result.corruptBytes += UInt64(v.corruptSectors) * 512
                    if !v.allOK, result.firstErrorOffset == nil { result.firstErrorOffset = v.firstBadOffset ?? o }
                    map.mark(o, whole, v.allOK ? CellState.ok : CellState.bad)
                }
                if whole < n {
                    let lost = UInt64(n - whole)
                    if failed { result.readErrorBytes += lost } else { result.missingBytes += lost }
                    if result.firstErrorOffset == nil { result.firstErrorOffset = o + UInt64(whole) }
                    map.mark(o + UInt64(whole), n - whole, failed ? CellState.ioError : CellState.bad)
                }
                inFile += UInt64(n)
                meter.add(n)
            }
            base += length
        }
        meter.finish()
        result.readSeries = series.finish()
        result.readSpeed = Double(global) / max(monotonicNow() - readStart, 0.001)
        sink(.partial(key: "readSpeed", value: result.readSpeed))
        result.cells = map.cells

        sink(.progress(JobProgress(phase: L("Tesztfájlok törlése"), fraction: 1)))
        cleanup()
        result.duration = monotonicNow() - started
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return result
    }
}
