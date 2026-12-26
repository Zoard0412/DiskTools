import Foundation

/// Fájlrendszerek, amelyekre formázni tudunk (a diskutil megnevezéseivel).
enum FileSystemChoice: String, CaseIterable, Identifiable {
    case exfat = "ExFAT"
    case fat32 = "FAT32"
    case apfs = "APFS"
    case hfs = "JHFS+"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .exfat: return "ExFAT"
        case .fat32: return "MS-DOS (FAT32)"
        case .apfs: return "APFS"
        case .hfs: return L("Mac OS Extended (naplózott)")
        }
    }

    var hint: String {
        switch self {
        case .exfat: return L("Windows, Mac, fényképezőgépek, TV-k; 4 GB-nál nagyobb fájlok is")
        case .fat32: return L("A legszélesebb körben olvasható; egy fájl legfeljebb 4 GB lehet")
        case .apfs: return L("Csak Mac (SSD-re és külső SSD-re ajánlott)")
        case .hfs: return L("Csak Mac (régebbi rendszerekhez, merevlemezre)")
        }
    }

    /// A kötetnév a fájlrendszer szabályai szerint (FAT: nagybetűs, legfeljebb 11 karakter).
    func sanitizedName(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch self {
        case .fat32:
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " _-"))
            let ascii = trimmed.folding(options: .diacriticInsensitive, locale: nil).uppercased()
                .unicodeScalars.filter { allowed.contains($0) && $0.isASCII }
            let s = String(String.UnicodeScalarView(ascii)).prefix(11)
            return s.isEmpty ? L("NEVTELEN") : String(s)
        case .exfat:
            // A diskutil legfeljebb 11 karakteres exFAT-nevet fogad el, és a paramétert bontott (NFD)
            // alakban kapja meg – az ékezetes betű ezért kettőnek számít.
            var s = trimmed
            while s.decomposedStringWithCanonicalMapping.utf16.count > 11 { s.removeLast() }
            s = s.trimmingCharacters(in: .whitespaces)
            return s.isEmpty ? L("Névtelen") : s
        default:
            return trimmed.isEmpty ? L("Névtelen") : trimmed
        }
    }
}

enum PartitionScheme: String, CaseIterable, Identifiable {
    case mbr = "MBR"
    case gpt = "GPT"
    case apm = "APM"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .mbr: return L("Fő rendszerindító rekord (MBR)")
        case .gpt: return L("GUID partíciós térkép (GPT)")
        case .apm: return L("Apple partíciós térkép")
        }
    }
}

/// Egy tervezett partíció az új elrendezésben.
struct PartitionSpec: Identifiable, Equatable {
    var id = UUID()
    var fileSystem: FileSystemChoice? = .exfat   // nil = szabadon hagyott terület
    var name = L("Névtelen")
    var sizeBytes: UInt64?                       // nil = a fennmaradó hely
}

/// A lemez egy szakasza: partíció vagy le nem foglalt terület (a tényleges elhelyezkedés szerint).
struct LayoutSegment: Identifiable {
    let id: String
    let partition: DiskNode?
    let offset: UInt64
    let size: UInt64
    var isFree: Bool { partition == nil }
}

extension DiskNode {
    /// A lemez partíciói és a köztük / utánuk lévő szabad területek, címsorrendben.
    var layout: [LayoutSegment] {
        guard isWhole else { return [] }
        if isVolumeWithoutMap { return [LayoutSegment(id: bsdName, partition: self, offset: 0, size: size)] }
        let minGap = min(max(size / 400, 4 * MiB), 200 * MiB)
        var out: [LayoutSegment] = []
        var cursor: UInt64 = 0
        let parts = children.sorted { ($0.partitionOffset ?? UInt64.max) < ($1.partitionOffset ?? UInt64.max) }
        for p in parts {
            let start = p.partitionOffset ?? cursor
            if start > cursor, start - cursor >= minGap {
                out.append(LayoutSegment(id: "free-\(cursor)", partition: nil, offset: cursor, size: start - cursor))
            }
            out.append(LayoutSegment(id: p.bsdName, partition: p, offset: start, size: p.size))
            cursor = max(cursor, start + p.size)
        }
        if size > cursor, size - cursor >= minGap {
            out.append(LayoutSegment(id: "free-\(cursor)", partition: nil, offset: cursor, size: size - cursor))
        }
        return out
    }

    var freeSpaceBytes: UInt64 { layout.filter { $0.isFree }.reduce(0) { $0 + $1.size } }
}

/// Lemezműveletek a diskutil segítségével (külső lemezeken rendszergazdai jog nélkül is működnek).
enum DiskOps {
    /// diskutil futtatása: a kimenet sorai a naplóba, a százalékok a folyamatjelzőbe kerülnek.
    @discardableResult
    static func run(_ args: [String], title: String, timeout: TimeInterval = 900, control: JobControl? = nil,
                    sink: JobSink? = nil) throws -> String {
        sink?(.progress(JobProgress(phase: title, fraction: 0)))
        var pending = ""
        let lock = NSLock()
        let r = Shell.diskutil(args, timeout: timeout, control: control) { chunk in
            guard let sink else { return }
            lock.lock(); defer { lock.unlock() }
            pending += chunk
            // Százalék (pl. a nullázás „[ - 0%..10%..20% ]" sora).
            if let range = chunk.range(of: #"(\d{1,3})(\.\d+)?%"#, options: [.regularExpression, .backwards]),
               let value = Double(chunk[range].dropLast().replacingOccurrences(of: ",", with: ".")) {
                sink(.progress(JobProgress(phase: title, fraction: min(1, value / 100))))
            }
            while let nl = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                let line = pending[pending.startIndex..<nl].trimmingCharacters(in: .whitespaces)
                pending.removeSubrange(pending.startIndex...nl)
                if !line.isEmpty, !isNoise(line) { sink(.log(line)) }
            }
        }
        if r.cancelled { throw JobCancelled() }
        if !r.ok {
            var message = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if message.isEmpty {
                message = r.text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).last.map(String.init) ?? ""
            }
            if r.timedOut { message = L("a művelet nem fejeződött be időben") }
            throw JobError(L("\(title) – nem sikerült: \(message.isEmpty ? L("ismeretlen hiba") : message)"))
        }
        sink?(.progress(JobProgress(phase: title, fraction: 1)))
        return r.text
    }

    /// A formázóprogramok részletező sorai és a záró partíciólista nem kellenek a naplóba.
    private static func isNoise(_ line: String) -> Bool {
        if line.hasPrefix("[") || line.hasPrefix("#:") || line.hasPrefix("/dev/") || line.hasPrefix("(free space)") { return true }
        if line.range(of: #"^\d+:\s"#, options: .regularExpression) != nil { return true }
        // „Bytes per sector : 512” – 16 karakterre igazított kulcs, kettőspont, érték.
        if line.range(of: #"^.{16} : "#, options: .regularExpression) != nil { return true }
        return false
    }

    /// A teljes lemez törlése és újraformázása egyetlen kötettel.
    static func eraseDisk(whole: String, fileSystem: FileSystemChoice, name: String, scheme: PartitionScheme,
                          control: JobControl? = nil, sink: JobSink? = nil) throws {
        let scheme = fileSystem == .apfs ? .gpt : scheme   // az APFS csak GPT-n létezhet
        try run(["eraseDisk", fileSystem.rawValue, fileSystem.sanitizedName(name), scheme.rawValue, whole],
                title: L("Lemez formázása (\(fileSystem.title))"), control: control, sink: sink)
    }

    /// A teljes lemez újraparticionálása a megadott elrendezés szerint (minden adat törlődik).
    static func partitionDisk(whole: String, scheme: PartitionScheme, parts: [PartitionSpec],
                              control: JobControl? = nil, sink: JobSink? = nil) throws {
        try run(partitionArguments(whole: whole, scheme: scheme, parts: parts),
                title: L("Lemez particionálása"), control: control, sink: sink)
    }

    static func partitionArguments(whole: String, scheme: PartitionScheme, parts: [PartitionSpec]) -> [String] {
        var args = ["partitionDisk", whole, String(parts.count), scheme.rawValue]
        for p in parts {
            if let fs = p.fileSystem {
                args += [fs.rawValue, fs.sanitizedName(p.name)]
            } else {
                args += ["Free Space", "none"]
            }
            args.append(p.sizeBytes.map { "\($0)B" } ?? "R")
        }
        return args
    }

    /// Egy partíció (kötet) újraformázása.
    static func eraseVolume(bsd: String, fileSystem: FileSystemChoice, name: String,
                            control: JobControl? = nil, sink: JobSink? = nil) throws {
        try run(["eraseVolume", fileSystem.rawValue, fileSystem.sanitizedName(name), bsd],
                title: L("Kötet formázása (\(fileSystem.title))"), control: control, sink: sink)
    }

    /// Partíció törlése: a helye szabad területté válik.
    static func deletePartition(bsd: String, control: JobControl? = nil, sink: JobSink? = nil) throws {
        try run(["eraseVolume", "Free Space", "none", bsd], title: L("Partíció törlése"), control: control, sink: sink)
    }

    /// APFS-konténer megszüntetése: a tároló partíció helye szabad területté válik.
    static func deleteAPFSContainer(store: String, control: JobControl? = nil, sink: JobSink? = nil) throws {
        try run(["apfs", "deleteContainer", store], title: L("APFS-konténer törlése"), control: control, sink: sink)
    }

    /// Új partíció a szabad helyre (csak GPT partíciós térképen). `after`: a megelőző partíció, vagy a teljes lemez.
    static func addPartition(after: String, fileSystem: FileSystemChoice, name: String, sizeBytes: UInt64?,
                             control: JobControl? = nil, sink: JobSink? = nil) throws {
        try run(["addPartition", after, fileSystem.rawValue, fileSystem.sanitizedName(name), sizeBytes.map { "\($0)B" } ?? "0"],
                title: L("Partíció létrehozása"), control: control, sink: sink)
    }

    static func rename(bsd: String, name: String, fileSystem: FileSystemChoice?, sink: JobSink? = nil) throws {
        let clean = fileSystem?.sanitizedName(name) ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
        try run(["rename", bsd, clean], title: L("Kötet átnevezése"), timeout: 120, sink: sink)
    }

    static func mount(bsd: String, sink: JobSink? = nil) throws {
        try run(["mount", bsd], title: L("Kötet csatolása"), timeout: 120, sink: sink)
    }

    static func unmount(bsd: String, force: Bool = false, sink: JobSink? = nil) throws {
        try run(["unmount"] + (force ? ["force"] : []) + [bsd], title: L("Kötet leválasztása"), timeout: 120, sink: sink)
    }

    static func mountDisk(whole: String, sink: JobSink? = nil) throws {
        try run(["mountDisk", whole], title: L("Kötetek csatolása"), timeout: 120, sink: sink)
    }

    static func unmountDisk(whole: String, force: Bool = false, sink: JobSink? = nil) throws {
        try run(["unmountDisk"] + (force ? ["force"] : []) + [whole], title: L("Kötetek leválasztása"), timeout: 120, sink: sink)
    }

    static func eject(whole: String, sink: JobSink? = nil) throws {
        try run(["eject", whole], title: L("Lemez kiadása"), timeout: 120, sink: sink)
    }

    /// Elsősegély: kötet vagy partíciós térkép ellenőrzése, illetve javítása. A teljes naplót visszaadja.
    static func firstAid(bsd: String, isWhole: Bool, repair: Bool, control: JobControl? = nil,
                         sink: JobSink? = nil) throws -> (ok: Bool, log: [String]) {
        let verb = isWhole ? (repair ? "repairDisk" : "verifyDisk") : (repair ? "repairVolume" : "verifyVolume")
        let title = repair ? L("Javítás") : L("Ellenőrzés")
        sink?(.progress(JobProgress(phase: "\(title) (\(bsd))…", fraction: 0.05)))
        var pending = ""
        var lines: [String] = []
        let lock = NSLock()
        // A repairDisk megerősítést kér a szabványos bemeneten – a felület ezt már megkérdezte, ezért igennel válaszolunk.
        let r = Shell.diskutil([verb, bsd], timeout: 6 * 3600, control: control, input: repair && isWhole ? "y\n" : nil) { chunk in
            lock.lock(); defer { lock.unlock() }
            pending += chunk
            while let nl = pending.firstIndex(where: { $0 == "\n" || $0 == "\r" }) {
                let line = pending[pending.startIndex..<nl].trimmingCharacters(in: .whitespaces)
                pending.removeSubrange(pending.startIndex...nl)
                if !line.isEmpty {
                    lines.append(line)
                    sink?(.log(line))
                }
            }
        }
        if r.cancelled { throw JobCancelled() }
        if r.timedOut { throw JobError(L("\(title) – a művelet nem fejeződött be időben.")) }
        lock.lock()
        let rest = pending.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rest.isEmpty { lines.append(rest) }
        let out = lines
        lock.unlock()
        sink?(.progress(JobProgress(phase: title, fraction: 1)))
        let errors = r.stderr.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return (r.status == 0, out + errors)
    }

    /// Az MBR 32 bites szektorszámai legfeljebb ekkora lemezt tudnak leírni (512 bájtos szektorokkal).
    static let mbrLimit: UInt64 = 2_199_023_255_552

    /// Elfér-e, illetve létrehozható-e ekkora köteten a fájlrendszer (a hiba így érthető, még a lemez törlése előtt kiderül).
    static func validateSize(_ fileSystem: FileSystemChoice, _ size: UInt64) throws {
        guard fileSystem == .fat32 else { return }
        if size > mbrLimit { throw JobError(L("A FAT32 legfeljebb 2 TB-os lehet – ekkora kötethez válaszd az ExFAT-ot.")) }
        if size < 35_000_000 { throw JobError(L("A FAT32 kötetnek legalább 35 MB kell – ilyen kis mérethez válaszd az ExFAT-ot.")) }
    }

    /// Ajánlott partíciós térkép: cserélhető tárolón MBR (fényképezőgépek, TV-k), nagy vagy fix lemezen GPT.
    static func recommendedScheme(size: UInt64, removable: Bool, fileSystem: FileSystemChoice? = nil) -> PartitionScheme {
        if fileSystem == .apfs || size > 2_000_000_000_000 { return .gpt }
        return removable ? .mbr : .gpt
    }

    /// Ajánlott fájlrendszer a méret alapján (az SD-szabvány szerint 32 GB-ig FAT32, afölött exFAT).
    static func recommendedFileSystem(forSize size: UInt64) -> FileSystemChoice {
        size <= 32_500_000_000 ? .fat32 : .exfat
    }
}
