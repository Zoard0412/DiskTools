import Foundation
import Compression
import CryptoKit

struct ImageResult {
    enum Kind { case save, restore }
    var kind: Kind
    var path: String
    var dataBytes: UInt64 = 0          // a lemezről olvasott / a lemezre írt nyers adat
    var fileBytes: UInt64 = 0          // a képfájl mérete
    var sha256 = ""
    var readErrorBytes: UInt64 = 0
    var compressed = false
    var verified: Bool?                // visszaolvasásos ellenőrzés (csak visszaírásnál)
    var speed: Double = 0
    var duration: Double = 0
}

/// A visszaírandó lemezkép adatfolyama (sima vagy menet közben kibontott).
protocol ImageSource: AnyObject {
    /// Legfeljebb `max` bájt olvasása; 0 = nincs több adat.
    func read(into buffer: UnsafeMutableRawPointer, max: Int) throws -> Int
    /// A (tömörített) fájl feldolgozott hányada, 0…1.
    var consumedFraction: Double { get }
    /// A kibontott méret, ha előre ismert.
    var knownSize: UInt64? { get }
    var isCompressed: Bool { get }
    var formatName: String { get }
    func close()
}

/// Közönséges, tömörítetlen képfájl.
final class PlainImageSource: ImageSource {
    private var fd: Int32
    private let size: UInt64
    private var position: UInt64 = 0
    let formatName = L("nyers lemezkép")
    let isCompressed = false

    init(path: String) throws {
        fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw JobError(L("A képfájl nem nyitható meg: \(path)")) }
        var st = stat()
        fstat(fd, &st)
        size = UInt64(max(0, st.st_size))
    }

    deinit { close() }

    var knownSize: UInt64? { size }
    var consumedFraction: Double { size > 0 ? Double(position) / Double(size) : 1 }

    func read(into buffer: UnsafeMutableRawPointer, max: Int) throws -> Int {
        while true {
            let r = Darwin.read(fd, buffer, max)
            if r < 0 {
                if errno == EINTR { continue }
                throw JobError(L("A képfájl olvasása nem sikerült: \(String(cString: strerror(errno)))"))
            }
            position += UInt64(r)
            return r
        }
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}

/// Külső kibontóprogramon (gzip, bzip2, bsdtar, zstd) átvezetett képfájl. A fájlt alapesetben mi nyitjuk meg, a program
/// a szabványos bemenetén kapja – így a közös fájlpozícióból látszik, mennyit dolgozott már fel.
final class ProcessImageSource: ImageSource {
    private let process = Process()
    private var inputFD: Int32 = -1
    private let outputFD: Int32
    private let pipe = Pipe()
    private let fileSize: UInt64
    private var finished = false
    private var toSkip: UInt64
    private var position: UInt64 = 0
    let knownSize: UInt64?
    let isCompressed = true
    let formatName: String

    /// `skip` / `size`: a kibontott adatfolyamnak csak ez a szakasza kell (több fájlt tartalmazó archívumnál).
    /// `feedInput: false`: a program az argumentumai közt kapott útvonalról maga olvassa a fájlt.
    init(path: String, tool: String, arguments: [String], formatName: String, feedInput: Bool = true,
         skip: UInt64 = 0, size: UInt64? = nil) throws {
        self.formatName = formatName
        toSkip = skip
        knownSize = size
        var st = stat()
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw JobError(L("A képfájl nem nyitható meg: \(path)")) }
        fstat(fd, &st)
        fileSize = UInt64(max(0, st.st_size))
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        if feedInput {
            inputFD = fd
            process.standardInput = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        } else {
            Darwin.close(fd)
            process.standardInput = FileHandle.nullDevice
        }
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        outputFD = pipe.fileHandleForReading.fileDescriptor
        do {
            try process.run()
        } catch {
            if inputFD >= 0 { Darwin.close(inputFD) }
            inputFD = -1
            throw JobError(L("A kibontóprogram nem indítható: \(tool)"))
        }
        // A cső író végét a szülőben le kell zárni, különben soha nem érkezik fájlvége.
        try? pipe.fileHandleForWriting.close()
    }

    deinit { close() }

    var consumedFraction: Double {
        if finished { return 1 }
        if let knownSize { return knownSize > 0 ? min(1, Double(position) / Double(knownSize)) : 1 }
        guard fileSize > 0, inputFD >= 0 else { return 0 }
        let pos = lseek(inputFD, 0, SEEK_CUR)
        return pos < 0 ? 0 : min(1, Double(pos) / Double(fileSize))
    }

    private func readPipe(_ buffer: UnsafeMutableRawPointer, _ max: Int) throws -> Int {
        while true {
            let r = Darwin.read(outputFD, buffer, max)
            if r >= 0 { return r }
            if errno == EINTR { continue }
            throw JobError(L("A kibontott adat olvasása nem sikerült: \(String(cString: strerror(errno)))"))
        }
    }

    /// A kibontó kilépésének megvárása: a hibakódja jelzi, ha a fájl sérült.
    private func finish() throws {
        finished = true
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw JobError(L("A lemezkép kibontása nem sikerült – a fájl sérült, vagy nem \(formatName)."))
        }
        if let knownSize, position < knownSize {
            throw JobError(L("A lemezkép csonka (váratlanul véget ért)."))
        }
    }

    func read(into buffer: UnsafeMutableRawPointer, max: Int) throws -> Int {
        if finished { return 0 }
        while toSkip > 0 {
            let r = try readPipe(buffer, Int(min(UInt64(max), toSkip)))
            if r == 0 { try finish(); return 0 }
            toSkip -= UInt64(r)
        }
        if let knownSize, position >= knownSize {
            // A kért fájl megvan; a maradékot csak azért olvassuk végig, hogy a kibontó hibajelzése is megérkezzen.
            while try readPipe(buffer, max) > 0 {}
            try finish()
            return 0
        }
        let want = knownSize.map { Int(min(UInt64(max), $0 - position)) } ?? max
        let r = try readPipe(buffer, want)
        if r == 0 { try finish() }
        position += UInt64(r)
        return r
    }

    func close() {
        if process.isRunning { process.terminate() }
        if inputFD >= 0 { Darwin.close(inputFD); inputFD = -1 }
    }
}

/// .xz lemezkép kibontása a rendszer beépített tömörítőjével (nem kell hozzá külön telepített program).
final class LZMAImageSource: ImageSource {
    private var fd: Int32
    private let fileSize: UInt64
    private var consumed: UInt64 = 0
    private let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    private let input = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 18)
    private var inputEOF = false
    private var ended = false
    let formatName = L("xz-tömörített lemezkép")
    let isCompressed = true

    init(path: String) throws {
        fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw JobError(L("A képfájl nem nyitható meg: \(path)")) }
        var st = stat()
        fstat(fd, &st)
        fileSize = UInt64(max(0, st.st_size))
        do { try startStream() } catch {
            Darwin.close(fd)
            fd = -1
            throw error
        }
    }

    private func startStream() throws {
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
            throw JobError(L("A kibontó nem indítható."))
        }
        stream.pointee.src_size = 0
    }

    /// Új adat a bemeneti pufferbe, ha az előző elfogyott.
    private func refill() throws {
        guard stream.pointee.src_size == 0, !inputEOF else { return }
        var r: Int
        repeat { r = Darwin.read(fd, input, 1 << 18) } while r < 0 && errno == EINTR
        if r < 0 { throw JobError(L("A képfájl olvasása nem sikerült: \(String(cString: strerror(errno)))")) }
        if r == 0 {
            inputEOF = true
        } else {
            consumed += UInt64(r)
            stream.pointee.src_ptr = UnsafePointer(input)
            stream.pointee.src_size = r
        }
    }

    /// Egy .xz fájl több egymás után fűzött adatfolyamból is állhat (köztük nullákkal). Igaz, ha van következő.
    private func beginNextStream() throws -> Bool {
        while true {
            try refill()
            if stream.pointee.src_size == 0 { return false }
            if stream.pointee.src_ptr.pointee != 0 { break }
            stream.pointee.src_ptr += 1
            stream.pointee.src_size -= 1
        }
        let rest = stream.pointee.src_ptr, count = stream.pointee.src_size
        let out = stream.pointee.dst_ptr, space = stream.pointee.dst_size
        compression_stream_destroy(stream)
        try startStream()
        stream.pointee.src_ptr = rest
        stream.pointee.src_size = count
        stream.pointee.dst_ptr = out
        stream.pointee.dst_size = space
        return true
    }

    deinit {
        close()
        compression_stream_destroy(stream)
        stream.deallocate()
        input.deallocate()
    }

    var knownSize: UInt64? { nil }
    var consumedFraction: Double { fileSize > 0 ? min(1, Double(consumed) / Double(fileSize)) : 1 }

    func read(into buffer: UnsafeMutableRawPointer, max: Int) throws -> Int {
        if ended { return 0 }
        stream.pointee.dst_ptr = buffer.assumingMemoryBound(to: UInt8.self)
        stream.pointee.dst_size = max
        while stream.pointee.dst_size == max {
            try refill()
            let status = compression_stream_process(stream, inputEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
            if status == COMPRESSION_STATUS_END {
                if try beginNextStream() { continue }
                ended = true
                break
            }
            if status == COMPRESSION_STATUS_ERROR {
                throw JobError(L("A lemezkép kibontása nem sikerült – a fájl sérült, vagy nem xz formátumú."))
            }
            if inputEOF, stream.pointee.src_size == 0, stream.pointee.dst_size == max {
                // Nincs több bemenet és kimenet sem keletkezett: csonka fájl.
                throw JobError(L("A tömörített lemezkép csonka (váratlanul véget ért)."))
            }
        }
        return max - stream.pointee.dst_size
    }

    func close() {
        if fd >= 0 { Darwin.close(fd); fd = -1 }
    }
}

enum ImageOps {
    /// Csomagolt vagy különleges formátum neve a kezdő bájtok alapján (nil = nyers adatnak tűnik).
    static func packedFormat(_ head: [UInt8]) -> String? {
        func starts(_ magic: [UInt8]) -> Bool { head.starts(with: magic) }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return "xz" }
        if starts([0x1F, 0x8B, 0x08]) { return "gzip" }
        if starts([0x42, 0x5A, 0x68]), head.count > 3, (0x31...0x39).contains(head[3]) { return "bzip2" }
        if starts([0x50, 0x4B, 0x03, 0x04]) { return "zip" }
        if starts([0x28, 0xB5, 0x2F, 0xFD]) { return "zstd" }
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7z" }
        if starts(Array("Rar!".utf8)) { return "rar" }
        if starts([0x51, 0x46, 0x49, 0xFB]) { return "qcow2" }
        if starts(Array("KDMV".utf8)) { return "vmdk" }
        if starts(Array("sprs".utf8)) { return "sparseimage" }
        if head.count >= 262, Array(head[257..<262]) == Array("ustar".utf8) { return "tar" }
        return nil
    }

    /// A képfájl formátumának felismerése a kezdő bájtok alapján. Amit nem tudunk nyers lemezképpé bontani, azt
    /// elutasítjuk – különben a csomag bájtjai kerülnének a lemezre.
    static func openSource(path: String) throws -> ImageSource {
        guard let handle = FileHandle(forReadingAtPath: path) else { throw JobError(L("A képfájl nem nyitható meg: \(path)")) }
        let head = [UInt8](handle.readData(ofLength: 512))
        let length = (try? handle.seekToEnd()) ?? 0
        var tail: [UInt8] = []
        if length >= 512, (try? handle.seek(toOffset: length - 512)) != nil { tail = [UInt8](handle.readData(ofLength: 4)) }
        try? handle.close()
        switch packedFormat(head) {
        case "xz":
            return try LZMAImageSource(path: path)
        case "gzip":
            return try ProcessImageSource(path: path, tool: "/usr/bin/gzip", arguments: ["-dc"], formatName: L("gzip-tömörített lemezkép"))
        case "bzip2":
            return try ProcessImageSource(path: path, tool: "/usr/bin/bzip2", arguments: ["-dc"], formatName: L("bzip2-tömörített lemezkép"))
        case "zip":
            let entry = try zipEntry(path: path)
            return try ProcessImageSource(path: path, tool: "/usr/bin/bsdtar", arguments: ["-xOf", path],
                                          formatName: L("zip-be csomagolt lemezkép (\(entry.name))"), feedInput: false, skip: entry.skip, size: entry.size)
        case "zstd":
            guard let zstd = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                throw JobError(L("A .zst lemezkép kibontásához a zstd program kell (telepítés: brew install zstd)."))
            }
            return try ProcessImageSource(path: path, tool: zstd, arguments: ["-dc"], formatName: L("zstd-tömörített lemezkép"))
        case .some(let other):
            throw JobError(L("Ez egy \(other) formátumú fájl, nem nyers lemezkép – előbb bontsd ki vagy alakítsd át .img formátumra."))
        case nil:
            if tail == Array("koly".utf8) {
                throw JobError(L("Ez tömörített Apple-lemezkép (.dmg), közvetlenül nem írható lemezre. Alakítsd át a Terminálban: hdiutil convert kép.dmg -format UDTO -o kép – majd a kapott .cdr fájlt válaszd ki."))
            }
            return try PlainImageSource(path: path)
        }
    }

    /// A zip-ben lévő lemezkép helye: a kibontott adatfolyamban a `skip` bájt után kezdődik, és `size` bájt hosszú.
    static func zipEntry(path: String) throws -> (name: String, skip: UInt64, size: UInt64) {
        let r = Shell.run("/usr/bin/bsdtar", ["-tvf", path], timeout: 120, environment: ["LC_ALL": "en_US.UTF-8"])
        guard r.ok else { throw JobError(L("A zip-fájl nem olvasható – sérült, vagy jelszóval védett.")) }
        return try chooseImage(inListing: r.text)
    }

    static func chooseImage(inListing text: String) throws -> (name: String, skip: UInt64, size: UInt64) {
        var files: [(name: String, skip: UInt64, size: UInt64)] = []
        var position: UInt64 = 0
        for line in text.split(separator: "\n") {
            // jogok, hivatkozások, tulajdonos, csoport, méret, hónap, nap, idő, név
            let f = line.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: true)
            guard f.count == 9, f[0].hasPrefix("-"), let size = UInt64(f[4]) else { continue }
            let name = String(f[8])
            let base = (name as NSString).lastPathComponent
            if !name.hasPrefix("__MACOSX/"), !base.hasPrefix("."), size > 0 { files.append((name, position, size)) }
            position += size
        }
        guard !files.isEmpty else { throw JobError(L("A zip-fájlban nincs lemezkép.")) }
        if files.count == 1 { return files[0] }
        let known: Set<String> = ["img", "iso", "raw", "bin", "dd", "image", "wic", "sdcard", "hddimg", "cdr"]
        let images = files.filter { known.contains(($0.name as NSString).pathExtension.lowercased()) }
        if images.count == 1 { return images[0] }
        let names = (images.isEmpty ? files : images).prefix(4).map { ($0.name as NSString).lastPathComponent }.joined(separator: ", ")
        throw JobError(images.isEmpty ? L("A zip-fájlban több fájl van, de egyik sem ismert lemezkép (\(names)). Bontsd ki, és válaszd ki a megfelelőt.")
                                      : L("A zip-fájlban több lemezkép is van (\(names)). Bontsd ki, és válaszd ki a megfelelőt."))
    }

    /// Az útvonalat hordozó kötet csatolási pontja és fájlrendszere (még nem létező fájlnál a mappájáé).
    static func volume(ofPath path: String) -> (mount: String, kind: String)? {
        var s = statfs()
        guard statfs(path, &s) == 0 || statfs((path as NSString).deletingLastPathComponent, &s) == 0 else { return nil }
        func text<T>(_ field: T) -> String { withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } }
        return (text(s.f_mntonname), text(s.f_fstypename))
    }

    private static func writeAll(_ fd: Int32, _ p: UnsafeRawPointer, _ count: Int) throws {
        var done = 0
        while done < count {
            let r = Darwin.write(fd, p + done, count - done)
            if r > 0 { done += r; continue }
            if r < 0, errno == EINTR { continue }
            throw JobError(L("A képfájl írása nem sikerült (megtelt a célmeghajtó?): \(String(cString: strerror(r < 0 ? errno : ENOSPC)))"))
        }
    }

    static func freeSpace(atPath path: String) -> UInt64? {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return nil }
        return UInt64(s.f_bavail) * UInt64(s.f_bsize)
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Mentés (lemez → fájl)

    /// A teljes eszköz bitről bitre történő mentése fájlba. Az olvashatatlan részek helyére nullák kerülnek.
    static func save(device: BlockDevice, to path: String, compress: Bool, control: JobControl,
                     sink: @escaping JobSink) throws -> ImageResult {
        let directory = (path as NSString).deletingLastPathComponent
        if !compress, let free = freeSpace(atPath: directory), free < device.size + 32 * MiB {
            throw JobError(L("Nincs elég szabad hely a célmappában: \(Fmt.bytes(device.size)) kell, de csak \(Fmt.bytes(free)) van. (Tömörítve kevesebb is elég lehet.)"))
        }
        if !compress, device.size >= 4 * GiB, volume(ofPath: path)?.kind == "msdos" {
            throw JobError(L("A célmeghajtó FAT32 formátumú, amin egy fájl legfeljebb 4 GB lehet. Válassz másik helyet (vagy ExFAT-ra formázott meghajtót)."))
        }
        let file = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard file >= 0 else { throw JobError(L("A képfájl nem hozható létre: \(path) – \(String(cString: strerror(errno)))")) }
        var result = ImageResult(kind: .save, path: path, compressed: compress)
        var gzip: Process?
        var pipeWriter: FileHandle?
        var finishedCleanly = false
        let step = BackgroundStep()
        defer {
            step.drain()
            // Hiba vagy megszakítás után nem marad csonka képfájl.
            if !finishedCleanly {
                try? pipeWriter?.close()
                if let gzip, gzip.isRunning { gzip.terminate() }
                Darwin.close(file)
                unlink(path)
            }
        }
        if compress {
            signal(SIGPIPE, SIG_IGN)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            p.arguments = ["-c", "-1"]
            let input = Pipe()
            p.standardInput = input
            p.standardOutput = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch { throw JobError(L("A tömörítő (gzip) nem indítható.")) }
            try? input.fileHandleForReading.close()
            pipeWriter = input.fileHandleForWriting
            gzip = p
        } else {
            _ = fcntl(file, F_NOCACHE, 1)   // a nagy képfájl ne szorítsa ki a gép lemezgyorsítótárát
        }
        let target = pipeWriter?.fileDescriptor ?? file

        let chunk = 4 * Int(MiB)
        let buffers = [AlignedBuffer(size: chunk), AlignedBuffer(size: chunk)]
        var round = 0
        var hasher = SHA256()
        let started = monotonicNow()
        let meter = Meter(total: device.size, phase: compress ? L("Lemezkép mentése (tömörítve)") : L("Lemezkép mentése"), base: 0, span: 1, sink: sink)
        sink(.log(L("\(Fmt.bytes(device.size)) mentése ide: \(path)")))
        var offset: UInt64 = 0
        var consecutiveErrors = 0
        while offset < device.size {
            try control.check()
            let buffer = buffers[round % 2]
            round += 1
            let n = Int(min(UInt64(chunk), device.size - offset))
            do {
                try device.read(at: offset, into: buffer.ptr, count: n)
                consecutiveErrors = 0
            } catch let error as DiskIOError {
                if error.deviceGone { throw JobError(L("A lemez eltűnt a mentés közben (kihúzták?).")) }
                // Hibás rész: kisebb darabokban újrapróbáljuk, ami nem megy, az nulla lesz.
                let failed = try SurfaceTest.failedParts(n, refine: consecutiveErrors < 2, blockSize: device.blockSize, control: control) { p, m in
                    try device.read(at: offset + UInt64(p), into: buffer.ptr + p, count: m)
                }
                for part in failed {
                    memset(buffer.ptr + part.lowerBound, 0, part.count)
                    if result.readErrorBytes == 0 { sink(.log(L("Olvasási hiba \(Fmt.bytes(offset + UInt64(part.lowerBound)))-nál – a hibás részek helyére nullák kerülnek."))) }
                    result.readErrorBytes += UInt64(part.count)
                }
                consecutiveErrors = failed.reduce(0) { $0 + $1.count } < n ? 0 : consecutiveErrors + 1
            }
            try step.finish()
            step.start {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.ptr, count: n))
                try writeAll(target, buffer.ptr, n)
            }
            offset += UInt64(n)
            meter.add(n)
        }
        try step.finish()
        if let gzip {
            try? pipeWriter?.close()
            gzip.waitUntilExit()
            guard gzip.terminationStatus == 0 else { throw JobError(L("A tömörítés nem sikerült.")) }
        }
        // A lezárás is jelezhet elmaradt írást (pl. hálózati vagy megtelt meghajtón).
        guard fsync(file) == 0 || errno == ENOTSUP || errno == EINVAL else {
            throw JobError(L("A képfájl kiírása nem fejeződött be: \(String(cString: strerror(errno)))"))
        }
        finishedCleanly = true
        Darwin.close(file)
        meter.finish()
        result.dataBytes = device.size
        result.sha256 = hex(hasher.finalize())
        result.fileBytes = ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.uint64Value ?? 0
        result.duration = monotonicNow() - started
        result.speed = result.duration > 0 ? Double(result.dataBytes) / result.duration : 0
        return result
    }

    // MARK: - Visszaírás (fájl → lemez)

    /// Lemezkép kiírása az eszközre (minden adat felülíródik), igény szerint visszaolvasásos ellenőrzéssel.
    static func restore(device: BlockDevice, from path: String, verify: Bool, control: JobControl,
                        sink: @escaping JobSink) throws -> ImageResult {
        let source = try openSource(path: path)
        defer { source.close() }
        if let known = source.knownSize {
            guard known > 0 else { throw JobError(L("A képfájl üres.")) }
            guard known <= device.size else {
                throw JobError(L("A lemezkép (\(Fmt.bytes(known))) nagyobb, mint a lemez (\(Fmt.bytes(device.size)))."))
            }
        }
        var result = ImageResult(kind: .restore, path: path, compressed: source.isCompressed)
        result.fileBytes = ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.uint64Value ?? 0
        sink(.log(L("Forrás: \(source.formatName), \(Fmt.bytes(result.fileBytes)).")))

        let chunk = 4 * Int(MiB)
        let buffers = [AlignedBuffer(size: chunk), AlignedBuffer(size: chunk)]
        var round = 0
        let step = BackgroundStep()
        defer { step.drain() }
        /// Az előző adag kiírásának megvárása, érthető hibaüzenettel.
        func finishWrite() throws {
            do { try step.finish() } catch let error as DiskIOError {
                if error.deviceGone { throw JobError(L("A lemez eltűnt a kiírás közben (kihúzták?).")) }
                throw JobError(L("\(error) – a kiírás megszakadt."))
            }
        }
        var hasher = SHA256()
        let started = monotonicNow()
        let writeSpan = verify ? 0.5 : 1.0
        let phase = L("Lemezkép kiírása")
        var lastEmit = 0.0
        var window: [(t: Double, bytes: UInt64)] = []
        var offset: UInt64 = 0

        func emit(force: Bool) {
            let now = monotonicNow()
            guard force || now - lastEmit >= 0.12 else { return }
            lastEmit = now
            window.append((now, offset))
            while window.count > 2, now - window[0].t > 2.5 { window.removeFirst() }
            var speed = 0.0
            if let first = window.first, now - first.t > 0.05 { speed = Double(offset - first.bytes) / (now - first.t) }
            let f = source.consumedFraction
            var eta: TimeInterval?
            if f > 0.01 {
                let elapsed = now - started
                eta = elapsed * (1 - f) / f + (verify ? elapsed / f * 0.6 : 0)
            }
            sink(.progress(JobProgress(phase: phase, fraction: writeSpan * f, done: offset, total: 0, speed: speed, eta: eta)))
        }

        emit(force: true)
        var ended = false
        while !ended {
            try control.check()
            let buffer = buffers[round % 2]
            round += 1
            var filled = 0
            while filled < chunk {
                let r = try source.read(into: buffer.ptr + filled, max: chunk - filled)
                if r == 0 { ended = true; break }
                filled += r
            }
            if filled == 0 { break }
            if offset == 0, let inner = packedFormat([UInt8](UnsafeRawBufferPointer(start: buffer.ptr, count: min(filled, 512)))) {
                // Dupla csomagolás (pl. .tar.gz vagy zip-ben lévő .xz): kiírva használhatatlan lenne.
                throw JobError(L("A fájl nem közvetlenül lemezképet, hanem egy további csomagot (\(inner)) tartalmaz. Bontsd ki, és a benne lévő lemezképet válaszd ki."))
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.ptr, count: filled))
            // A csonka utolsó blokkot nullákkal egészítjük ki a szektorhatárig.
            let block = max(device.blockSize, 512)
            let padded = (filled + block - 1) / block * block
            if padded > filled { memset(buffer.ptr + filled, 0, padded - filled) }
            guard offset + UInt64(filled) <= device.size else {
                throw JobError(L("A lemezkép nagyobb, mint a lemez (\(Fmt.bytes(device.size))) – a kiírás megszakadt."))
            }
            try finishWrite()
            let at = offset
            let count = min(padded, Int(device.size - offset))
            step.start { try device.write(at: at, from: buffer.ptr, count: count) }
            offset += UInt64(filled)
            emit(force: false)
        }
        try finishWrite()
        guard offset > 0 else { throw JobError(L("A képfájl nem tartalmaz adatot.")) }
        device.flush()
        emit(force: true)
        result.dataBytes = offset
        let written = hex(hasher.finalize())
        result.sha256 = written
        let writeDuration = monotonicNow() - started
        result.speed = writeDuration > 0 ? Double(offset) / writeDuration : 0
        sink(.log(L("Kiírva: \(Fmt.bytes(offset)), átlagosan \(Fmt.speed(result.speed)).")))

        if verify {
            var check = SHA256()
            let meter = Meter(total: offset, phase: L("Ellenőrzés visszaolvasással"), base: 0.5, span: 0.5, sink: sink)
            var position: UInt64 = 0
            let block = UInt64(max(device.blockSize, 512))
            while position < offset {
                try control.check()
                let buffer = buffers[round % 2]
                round += 1
                let want = Int(min(UInt64(chunk), offset - position))
                let aligned = Int(min((UInt64(want) + block - 1) / block * block, device.size - position))
                do {
                    try device.read(at: position, into: buffer.ptr, count: aligned)
                } catch let error as DiskIOError {
                    if error.deviceGone { throw JobError(L("A lemez eltűnt az ellenőrzés közben (kihúzták?).")) }
                    result.readErrorBytes += UInt64(want)
                    memset(buffer.ptr, 0, aligned)
                }
                try step.finish()
                step.start { check.update(bufferPointer: UnsafeRawBufferPointer(start: buffer.ptr, count: want)) }
                position += UInt64(want)
                meter.add(want)
            }
            try step.finish()
            meter.finish()
            result.verified = hex(check.finalize()) == written && result.readErrorBytes == 0
        }
        result.duration = monotonicNow() - started
        return result
    }
}
