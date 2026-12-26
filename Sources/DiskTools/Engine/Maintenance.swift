import Foundation

/// Egy karbantartó művelet (particionálás, formázás, elsősegély, lemezkép…) megjeleníthető eredménye.
struct MaintenanceReport {
    enum Tone { case good, warn, bad }
    var title: String
    var tone: Tone = .good
    var lines: [String] = []
    var date = Date()

    var text: String { ([title] + lines).joined(separator: "\n") }
}

/// A lemezt módosító műveletek közös, védett belépési pontjai (a felület és a parancssor is ezeket hívja).
extension Operations {
    /// Azonosítás + jogosultság + zárolás, majd a művelet. `destructive`: adatvesztéssel járhat → belső lemezen tilos.
    static func modify<T>(_ node: DiskNode, destructive: Bool, _ body: (_ node: DiskNode, _ whole: DiskNode) throws -> T) throws -> T {
        let current = try verifyIdentity(node)
        guard let whole = DiskInventory.topLevel(containing: current.bsdName, in: DiskInventory.scan()) else {
            throw JobError(L("A lemez (\(node.bsdName)) már nem található."))
        }
        if destructive {
            guard !whole.isInternal else {
                throw JobError(L("Biztonsági okból a belső lemezeken nem végezhető adatvesztéssel járó művelet."))
            }
            guard !whole.hostsRunningSystem else { throw JobError(L("Erről a lemezről fut a rendszer, ezért itt nem módosítható.")) }
            guard whole.writable else { throw JobError(L("A lemez írásvédett.")) }
            guard !whole.isSynthesized else { throw JobError(L("Ez a művelet csak fizikai lemezen végezhető.")) }
        }
        guard let lock = DeviceLock.acquire(whole.bsdName) else {
            throw JobError(L("Ezen a lemezen (\(whole.bsdName)) éppen egy másik DiskTools-művelet fut."))
        }
        defer { withExtendedLifetime(lock) {} }
        return try body(current, whole)
    }

    private static func describeLayout(_ bsd: String) -> [String] {
        guard let disk = DiskInventory.find(bsd, in: DiskInventory.scan()) else { return [] }
        var out = [L("Partíciós térkép: \(disk.schemeName)")]
        for segment in disk.layout {
            if let p = segment.partition {
                out.append("  \(p.bsdName)  \(p.displayName) – \(p.typeName), \(Fmt.bytes(p.size))")
            } else {
                out.append(L("  (szabad terület) – \(Fmt.bytes(segment.size))"))
            }
        }
        return out
    }

    // MARK: - Particionálás és formázás

    static func validate(parts: [PartitionSpec], scheme: PartitionScheme, diskSize: UInt64) throws {
        guard !parts.isEmpty else { throw JobError(L("Legalább egy partíciót meg kell adni.")) }
        if scheme == .mbr, parts.count > 4 {
            throw JobError(L("Az MBR partíciós térkép legfeljebb 4 partíciót tud – válaszd a GPT-t, vagy adj meg kevesebbet."))
        }
        guard parts.count <= 16 else { throw JobError(L("Legfeljebb 16 partíció adható meg.")) }
        guard parts.contains(where: { $0.fileSystem != nil }) else { throw JobError(L("Legalább egy valódi (nem szabad terület) partíció kell.")) }
        if scheme != .gpt, parts.contains(where: { $0.fileSystem == .apfs }) {
            throw JobError(L("APFS kötet csak GUID (GPT) partíciós térképen hozható létre."))
        }
        guard parts.filter({ $0.sizeBytes == nil }).count <= 1 else {
            throw JobError(L("Csak egy partíció kaphatja meg a „maradék” helyet."))
        }
        if scheme == .mbr, diskSize > DiskOps.mbrLimit {
            throw JobError(L("Az MBR partíciós térkép legfeljebb 2 TB-os lemezt tud kezelni – válaszd a GUID (GPT) térképet."))
        }
        // Telítődő összeadás: egy elgépelt, óriási méret se okozhasson túlcsordulást.
        let fixed = parts.compactMap { $0.sizeBytes }.reduce(UInt64(0)) { let (sum, over) = $0.addingReportingOverflow($1); return over ? .max : sum }
        if parts.contains(where: { $0.sizeBytes == 0 }) { throw JobError(L("A partíció mérete nem lehet nulla.")) }
        // A partíciós térképnek és az igazításnak is kell hely.
        let reserve: UInt64 = 4 * MiB
        guard diskSize > reserve, fixed <= diskSize - reserve else {
            throw JobError(L("A megadott méretek összege (\(Fmt.bytes(fixed))) nem fér el a lemezen (\(Fmt.bytes(diskSize)))."))
        }
        if parts.contains(where: { $0.sizeBytes == nil }), diskSize - fixed < 16 * MiB {
            throw JobError(L("A „maradék” partíciónak nem marad elég hely."))
        }
        for part in parts {
            if let fs = part.fileSystem { try DiskOps.validateSize(fs, part.sizeBytes ?? (diskSize - fixed)) }
        }
    }

    /// A teljes lemez újraparticionálása (minden adat törlődik).
    static func repartition(disk: DiskNode, scheme: PartitionScheme, parts: [PartitionSpec],
                            control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(disk, destructive: true) { d, _ in
            guard d.isWhole else { throw JobError(L("Particionálni csak teljes lemezt lehet.")) }
            try validate(parts: parts, scheme: scheme, diskSize: d.size)
            try DiskOps.partitionDisk(whole: d.bsdName, scheme: scheme, parts: parts, control: control, sink: sink)
            return MaintenanceReport(title: L("A lemez particionálása elkészült."), lines: describeLayout(d.bsdName))
        }
    }

    /// A teljes lemez törlése egyetlen kötettel.
    static func eraseWhole(disk: DiskNode, plan: FormatPlan, control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(disk, destructive: true) { d, _ in
            guard d.isWhole else { throw JobError(L("Ez a művelet teljes lemezre vonatkozik.")) }
            try DiskOps.validateSize(plan.fileSystem, d.size)
            try DiskOps.eraseDisk(whole: d.bsdName, fileSystem: plan.fileSystem, name: plan.name, scheme: plan.scheme(for: d), control: control, sink: sink)
            return MaintenanceReport(title: L("A lemez formázása elkészült (\(plan.fileSystem.title))."), lines: describeLayout(d.bsdName))
        }
    }

    /// A megelőző partíció (vagy a teljes lemez), ami után a megadott kezdetű szabad terület következik.
    private static func anchor(for offset: UInt64, on whole: DiskNode) throws -> String {
        let before = whole.children.filter { ($0.partitionOffset ?? 0) < offset }.max { ($0.partitionOffset ?? 0) < ($1.partitionOffset ?? 0) }
        if let before { return before.bsdName }
        if whole.children.isEmpty { return whole.bsdName }
        throw JobError(L("A lemez elején lévő szabad helyre a rendszer nem tud új partíciót tenni. Particionáld újra a teljes lemezt."))
    }

    /// Egy partíció újraformázása (a rajta lévő adat törlődik).
    static func formatPartition(_ node: DiskNode, fileSystem: FileSystemChoice, name: String,
                                control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(node, destructive: true) { n, whole in
            guard !n.isWhole else { throw JobError(L("Teljes lemezhez a „Lemez törlése” műveletet használd.")) }
            try DiskOps.validateSize(fileSystem, n.size)
            if n.isSynthesized || n.volumeKind == "apfs" {
                // APFS-köteten belül csak APFS-re lehet formázni.
                guard fileSystem == .apfs else {
                    throw JobError(L("Ez egy APFS-konténer kötete: más fájlrendszerre a hordozó partíciót (APFS-tároló) kell formázni."))
                }
                try DiskOps.eraseVolume(bsd: n.bsdName, fileSystem: .apfs, name: name, control: control, sink: sink)
            } else if !n.children.isEmpty || n.content == "7C3457EF-0000-11AA-AA11-00306543ECAC" || n.content == "Apple_APFS" {
                // APFS-tároló: a konténert előbb meg kell szüntetni, a helyére új partíció kerül.
                guard whole.content == "GUID_partition_scheme" else {
                    throw JobError(L("Az APFS-tároló csak GPT lemezen formázható át."))
                }
                let offset = n.partitionOffset ?? 0
                let target = try anchor(for: offset, on: whole)
                try DiskOps.deleteAPFSContainer(store: n.bsdName, control: control, sink: sink)
                try DiskOps.addPartition(after: target, fileSystem: fileSystem, name: name, sizeBytes: nil, control: control, sink: sink)
            } else {
                if fileSystem == .apfs, whole.content != "GUID_partition_scheme" {
                    throw JobError(L("APFS kötet csak GUID (GPT) partíciós térképen hozható létre."))
                }
                try DiskOps.eraseVolume(bsd: n.bsdName, fileSystem: fileSystem, name: name, control: control, sink: sink)
            }
            return MaintenanceReport(title: L("A partíció formázása elkészült (\(fileSystem.title), „\(fileSystem.sanitizedName(name))”)."),
                                     lines: describeLayout(whole.bsdName))
        }
    }

    /// Partíció törlése: a helye szabad terület lesz.
    static func deletePartition(_ node: DiskNode, control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(node, destructive: true) { n, whole in
            guard !n.isWhole, !n.isSynthesized, n.partitionOffset != nil else {
                throw JobError(L("Csak a lemez saját partíciója törölhető."))
            }
            if !n.children.isEmpty || n.content == "7C3457EF-0000-11AA-AA11-00306543ECAC" || n.content == "Apple_APFS" {
                try DiskOps.deleteAPFSContainer(store: n.bsdName, control: control, sink: sink)
            } else {
                try DiskOps.deletePartition(bsd: n.bsdName, control: control, sink: sink)
            }
            return MaintenanceReport(title: L("A partíció törölve – a helye szabad terület lett."), lines: describeLayout(whole.bsdName))
        }
    }

    /// Új partíció egy szabad területre (csak GPT partíciós térképen).
    static func createPartition(on disk: DiskNode, freeOffset: UInt64, fileSystem: FileSystemChoice, name: String, sizeBytes: UInt64?,
                                control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(disk, destructive: true) { d, _ in
            guard d.isWhole else { throw JobError(L("Új partíció teljes lemezen hozható létre.")) }
            guard d.content == "GUID_partition_scheme" else {
                throw JobError(L("Meglévő partíciók mellé csak GUID (GPT) partíciós térképen lehet újat létrehozni. Ezen a lemezen ehhez a teljes lemezt újra kell particionálni."))
            }
            guard let gap = d.layout.first(where: { $0.isFree && $0.offset == freeOffset }) ?? d.layout.filter({ $0.isFree }).max(by: { $0.size < $1.size }) else {
                throw JobError(L("Nincs szabad terület a lemezen."))
            }
            if let sizeBytes, sizeBytes > gap.size { throw JobError(L("A kért méret (\(Fmt.bytes(sizeBytes))) nagyobb, mint a szabad terület (\(Fmt.bytes(gap.size))).")) }
            try DiskOps.validateSize(fileSystem, sizeBytes ?? gap.size)
            let target = try anchor(for: gap.offset, on: d)
            try DiskOps.addPartition(after: target, fileSystem: fileSystem, name: name, sizeBytes: sizeBytes, control: control, sink: sink)
            return MaintenanceReport(title: L("Az új partíció elkészült (\(fileSystem.title), „\(fileSystem.sanitizedName(name))”)."),
                                     lines: describeLayout(d.bsdName))
        }
    }

    /// Hamis kapacitású tároló „megszelídítése”: csak a valóban létező részre kerül partíció, a többi üresen marad.
    static func fixFakeCapacity(disk: DiskNode, realBytes: UInt64, fileSystem: FileSystemChoice, name: String,
                                control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(disk, destructive: true) { d, _ in
            guard d.isWhole else { throw JobError(L("Ez a művelet teljes lemezre vonatkozik.")) }
            // Biztonsági tartalék: a mért határ 97%-a, MiB-re lefelé kerekítve.
            let usable = UInt64(Double(realBytes) * 0.97) / MiB * MiB
            guard usable >= 64 * MiB, usable < d.size else { throw JobError(L("A valós kapacitás túl kicsi (vagy nem kisebb a névlegesnél) – nincs mit javítani.")) }
            let parts = [PartitionSpec(fileSystem: fileSystem, name: name, sizeBytes: usable),
                         PartitionSpec(fileSystem: nil, name: "", sizeBytes: nil)]
            try DiskOps.validateSize(fileSystem, usable)
            // Hamis tárolón az MBR a jó: egyetlen szektor a lemez elején. A GPT tartalék táblája a nem létező végére
            // kerülne, ezért csak akkor használjuk, ha a hazudott méret miatt az MBR nem jöhet szóba.
            let scheme: PartitionScheme = d.size > DiskOps.mbrLimit ? .gpt : .mbr
            try DiskOps.partitionDisk(whole: d.bsdName, scheme: scheme, parts: parts, control: control, sink: sink)
            var report = MaintenanceReport(title: L("A tároló a valós \(Fmt.bytes(usable)) méretére lett particionálva."), tone: .warn)
            report.lines = [L("A hamis terület lefoglalatlan maradt, így oda nem kerülhet adat."),
                            L("Figyelem: az ilyen tároló megbízhatatlan – fontos adatot ne tarts rajta.")] + describeLayout(d.bsdName)
            return report
        }
    }

    // MARK: - Kötetek kezelése

    static func fileSystemChoice(of node: DiskNode) -> FileSystemChoice? {
        switch node.volumeKind {
        case "msdos": return .fat32
        case "exfat": return .exfat
        case "apfs": return .apfs
        case "hfs": return .hfs
        default: return nil
        }
    }

    static func rename(_ node: DiskNode, to name: String, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(node, destructive: false) { n, whole in
            guard !n.isWhole || n.isVolumeWithoutMap else { throw JobError(L("Átnevezni kötetet lehet, nem a teljes lemezt.")) }
            guard !whole.isInternal else { throw JobError(L("A belső lemez köteteit itt nem lehet átnevezni.")) }
            guard n.mountPoint != nil else { throw JobError(L("Az átnevezéshez a kötetnek csatolva kell lennie.")) }
            try DiskOps.rename(bsd: n.bsdName, name: name, fileSystem: fileSystemChoice(of: n), sink: sink)
            let now = DiskInventory.find(n.bsdName, in: DiskInventory.scan())
            return MaintenanceReport(title: L("A kötet új neve: „\(now?.volumeName ?? name)”."))
        }
    }

    static func setMounted(_ node: DiskNode, mounted: Bool, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(node, destructive: false) { n, whole in
            if n.isWhole {
                if mounted { try DiskOps.mountDisk(whole: n.bsdName, sink: sink) } else {
                    guard !whole.isInternal else { throw JobError(L("A belső lemez kötetei nem választhatók le.")) }
                    try DiskOps.unmountDisk(whole: n.bsdName, sink: sink)
                }
                return MaintenanceReport(title: mounted ? L("A lemez kötetei csatolva.") : L("A lemez összes kötete leválasztva."))
            }
            if mounted { try DiskOps.mount(bsd: n.bsdName, sink: sink) } else {
                if let m = n.mountPoint, m == "/" || m.hasPrefix("/System/") { throw JobError(L("A rendszerkötet nem választható le.")) }
                try DiskOps.unmount(bsd: n.bsdName, sink: sink)
            }
            return MaintenanceReport(title: mounted ? L("A kötet csatolva.") : L("A kötet leválasztva."))
        }
    }

    static func eject(_ disk: DiskNode, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(disk, destructive: false) { _, whole in
            guard !whole.isInternal else { throw JobError(L("A belső lemez nem adható ki.")) }
            try DiskOps.eject(whole: whole.bsdName, sink: sink)
            return MaintenanceReport(title: L("A lemez kiadva – most már biztonságosan kihúzható."))
        }
    }

    /// Elsősegély: ellenőrzés vagy javítás, a teljes naplóval. Teljes lemeznél a partíciós térképet (GPT)
    /// és sorban az összes ismert fájlrendszerű kötetet is megvizsgálja.
    static func firstAid(_ node: DiskNode, repair: Bool, control: JobControl, sink: @escaping JobSink) throws -> MaintenanceReport {
        try modify(node, destructive: false) { n, whole in
            if repair, whole.isInternal { throw JobError(L("A belső lemez javítását a rendszer saját Lemezkezelőjével (vagy helyreállítási módban) végezd.")) }
            var targets: [(bsd: String, isWhole: Bool, label: String)] = []
            if n.isWhole {
                if n.content == "GUID_partition_scheme" { targets.append((n.bsdName, true, L("Partíciós térkép"))) }
                func collect(_ p: DiskNode) {
                    if !p.children.isEmpty { p.children.forEach(collect) } else if p.volumeKind != nil { targets.append((p.bsdName, false, p.displayName)) }
                }
                n.children.forEach(collect)
                if n.isVolumeWithoutMap { targets.append((n.bsdName, false, n.volumeName ?? n.displayName)) }
                guard !targets.isEmpty else { throw JobError(L("A lemezen nincs ellenőrizhető partíciós térkép vagy kötet.")) }
            } else if !n.children.isEmpty {
                n.children.filter { $0.volumeKind != nil }.forEach { targets.append(($0.bsdName, false, $0.displayName)) }
                guard !targets.isEmpty else { throw JobError(L("Ebben a tárolóban nincs ellenőrizhető kötet.")) }
            } else {
                guard n.volumeKind != nil else { throw JobError(L("Ezen a partíción nincs olyan fájlrendszer, amit a rendszer ellenőrizni tud (\(n.typeName)).")) }
                targets.append((n.bsdName, false, n.displayName))
            }
            var lines: [String] = []
            var failed: [String] = []
            var skipped = 0
            for (i, t) in targets.enumerated() {
                try control.check()
                sink(.progress(JobProgress(phase: "\(repair ? L("Javítás") : L("Ellenőrzés")): \(t.label) (\(i + 1)/\(targets.count))", fraction: Double(i) / Double(targets.count))))
                let outcome = try DiskOps.firstAid(bsd: t.bsd, isWhole: t.isWhole, repair: repair, control: control, sink: nil)
                // Kis lemezeken (EFI-partíció nélkül) a rendszer nem tudja ellenőrizni a térképet – ez nem hiba.
                if !outcome.ok, t.isWhole, outcome.log.contains(where: { $0.contains("-69771") || $0.localizedCaseInsensitiveContains("Unable to verify this whole disk") || $0.localizedCaseInsensitiveContains("Unable to repair this whole disk") }) {
                    lines.append(L("– \(t.label) (\(t.bsd)) – kihagyva: ezen a lemezen a rendszer nem tudja ellenőrizni a partíciós térképet"))
                    sink(.log(lines.last ?? ""))
                    skipped += 1
                    continue
                }
                lines.append("\(outcome.ok ? "✓" : "✗") \(t.label) (\(t.bsd)) – \(outcome.ok ? L("rendben") : (repair ? L("a javítás nem sikerült") : L("hibát jelez")))")
                sink(.log(lines.last ?? ""))
                // A részletekből a hibásaknál mindent, a jóknál csak a lényeget mutatjuk.
                let detail = outcome.ok ? outcome.log.filter { $0.localizedCaseInsensitiveContains("appears to be OK") } : outcome.log
                lines.append(contentsOf: detail.map { "    " + $0 })
                if !outcome.ok { failed.append(t.label) }
            }
            sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
            var report = MaintenanceReport(title: failed.isEmpty
                                           ? (repair ? L("A javítás lefutott – minden rendben.") : L("Nem található hiba (\(targets.count - skipped) elem ellenőrizve)."))
                                           : (repair ? L("A javítás nem mindenhol sikerült: \(failed.joined(separator: ", ")).") : L("Hibát jelez: \(failed.joined(separator: ", "))."))
                                           , tone: failed.isEmpty ? .good : .bad)
            report.lines = lines
            if !failed.isEmpty, !repair, !whole.isInternal { report.lines.append(L("Próbáld meg a „Javítás” gombbal. Ha az sem segít, mentsd le az adatokat, és formázd újra a kötetet.")) }
            return report
        }
    }

    // MARK: - Biztonságos törlés és lemezkép

    static func wipe(disk: DiskNode, random: Bool, formatAfter: FormatPlan?, control: JobControl,
                     sink: @escaping JobSink) throws -> MaintenanceReport {
        let d = try verifyIdentity(disk)
        try requireWritableTarget(d)
        if let formatAfter { try DiskOps.validateSize(formatAfter.fileSystem, d.size) }
        let run = try overwrite(d, formatAfter: formatAfter, sink: sink) { device in
            try Wiper.run(device: device, random: random, control: control, sink: sink)
        }
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        let r = run.value
        var report = MaintenanceReport(title: r.isComplete ? L("A lemez teljes tartalma felülírva (\(Fmt.bytes(r.writtenBytes))).")
                                                           : L("A felülírás hibákkal fejeződött be."),
                                       tone: r.isComplete ? .good : .bad)
        report.lines.append(L("Mód: \(random ? L("véletlen adat") : L("nullák")). Átlagos sebesség: \(Fmt.speed(r.speed)), időtartam: \(Fmt.duration(r.duration))."))
        if r.errorBytes > 0 { report.lines.append(L("Nem sikerült felülírni: \(Fmt.bytes(r.errorBytes)).")) }
        switch run.reformat {
        case .done(let s): report.lines.append(s)
        case .failed(let s):
            report.lines.append(s)
            if report.tone == .good { report.tone = .warn }
        case .notRequested: report.lines.append(L("A lemezen most nincs partíció – használat előtt formázni kell."))
        }
        return report
    }

    static func describe(_ r: ImageResult) -> MaintenanceReport {
        switch r.kind {
        case .save:
            var report = MaintenanceReport(title: r.readErrorBytes == 0 ? L("A lemezkép elkészült (\(Fmt.bytes(r.dataBytes))).")
                                                                        : L("A lemezkép elkészült, de olvasási hibákkal."),
                                           tone: r.readErrorBytes == 0 ? .good : .warn)
            report.lines.append(L("Fájl: \(r.path)"))
            report.lines.append(L("A fájl mérete: \(Fmt.bytes(r.fileBytes))\(r.compressed ? L(" (gzip-tömörítve)") : "")."))
            if r.readErrorBytes > 0 { report.lines.append(L("Olvashatatlan (nullákkal pótolt) rész: \(Fmt.bytes(r.readErrorBytes)).")) }
            report.lines.append(L("A lemez tartalmának SHA-256 ellenőrző összege: \(r.sha256)"))
            report.lines.append(L("Átlagos sebesség: \(Fmt.speed(r.speed)), időtartam: \(Fmt.duration(r.duration))."))
            return report
        case .restore:
            let bad = r.verified == false
            var report = MaintenanceReport(title: bad ? L("A LEMEZKÉP KIÍRÁSA HIBÁS – a visszaolvasott adat eltér!")
                                                      : L("A lemezkép kiírva a lemezre (\(Fmt.bytes(r.dataBytes)))."),
                                           tone: bad ? .bad : .good)
            report.lines.append(L("Forrás: \(r.path)"))
            switch r.verified {
            case .some(true): report.lines.append(L("Ellenőrzés: a lemezről visszaolvasott adat bitre egyezik a lemezképpel."))
            case .some(false): report.lines.append(L("Ellenőrzés: ELTÉRÉS – a tároló hibás vagy hamis kapacitású lehet. Futtasd a kapacitástesztet."))
            case .none: report.lines.append(L("Visszaolvasásos ellenőrzés nem történt."))
            }
            report.lines.append(L("A kiírt adat SHA-256 ellenőrző összege: \(r.sha256)"))
            report.lines.append(L("Átlagos írási sebesség: \(Fmt.speed(r.speed)), teljes időtartam: \(Fmt.duration(r.duration))."))
            return report
        }
    }

    /// A teljes lemez mentése képfájlba (a kötetek a mentés idejére leválasztva, hogy a kép ellentmondásmentes legyen).
    static func saveImage(disk: DiskNode, to path: String, compress: Bool, control: JobControl,
                          sink: @escaping JobSink) throws -> MaintenanceReport {
        let d = try verifyIdentity(disk)
        guard d.isWhole, !d.isSynthesized else { throw JobError(L("Lemezkép teljes fizikai lemezről készíthető.")) }
        let detach = !d.isInternal
        if let mount = ImageOps.volume(ofPath: path)?.mount, d.mountedVolumes.contains(where: { $0.mountPoint == mount }) {
            throw JobError(L("A lemezkép nem menthető ugyanarra a lemezre, amelyről készül (\(mount))."))
        }
        let r = try RawSession.run(wholeBSD: d.bsdName, writable: false, remountAfter: true, unmount: detach, sink: sink) { device in
            try ImageOps.save(device: device, to: path, compress: compress, control: control, sink: sink)
        }
        return describe(r)
    }

    /// Lemezkép kiírása a lemezre (minden adat felülíródik).
    static func restoreImage(disk: DiskNode, from path: String, verify: Bool, control: JobControl,
                             sink: @escaping JobSink) throws -> MaintenanceReport {
        let d = try verifyIdentity(disk)
        guard d.isWhole, !d.isSynthesized else { throw JobError(L("Lemezkép teljes fizikai lemezre írható.")) }
        try requireWritableTarget(d)
        if let mount = ImageOps.volume(ofPath: path)?.mount, d.mountedVolumes.contains(where: { $0.mountPoint == mount }) {
            throw JobError(L("A lemezkép azon a lemezen van, amelyre írni szeretnél (\(mount))."))
        }
        let r = try RawSession.run(wholeBSD: d.bsdName, writable: true, remountAfter: true, sink: sink) { device in
            do {
                return try ImageOps.restore(device: device, from: path, verify: verify, control: control, sink: sink)
            } catch {
                // Ha még semmi nem került a lemezre, az eredeti tartalom sértetlen.
                guard device.didWrite else { throw error }
                let state = L("A lemez tartalma így hiányos: írd ki újra a lemezképet, vagy formázd meg a lemezt.")
                if error is JobCancelled { throw JobCancelled(note: state) }
                throw JobError("\(error) \(state)")
            }
        }
        return describe(r)
    }
}
