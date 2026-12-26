import Foundation

/// Parancssori diagnosztika és tesztkapuk. Ha egyik kapcsoló sem szerepel, a felület indul.
enum CLI {
    /// A futó parancs megszakítása; a Ctrl-C is ezen át érkezik, hogy az eredeti adatok visszaírása ne maradjon el.
    static let control = JobControl()
    private static var interrupt: DispatchSourceSignal?

    private static func handleInterrupt() {
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler {
            print("Megszakítás – a program még rendbe teszi a lemezt…")
            control.cancel()
        }
        source.resume()
        interrupt = source
    }

    static func handle(_ argv: [String]) -> Bool {
        guard argv.count >= 2, argv[1].hasPrefix("--") else { return false }
        let args = Array(argv.dropFirst(2))
        setvbuf(stdout, nil, _IOLBF, 0)
        Language.use(value(argv, "--lang") ?? "hu")      // a parancssor magyar; --lang <kód> az előnézethez
        if argv[1] != "--render-preview", argv[1] != "--selftest" { handleInterrupt() }
        do {
            switch argv[1] {
            case "--list": list(json: args.contains("--json"))
            case "--selftest": exit(SelfTest.run(args) ? 0 : 1)
            case "--probe": try probe(args)
            case "--fulltest": try fullTest(args)
            case "--readscan": try readScan(args)
            case "--filetest": try fileTest(args)
            case "--speed-file": try speedFile(args)
            case "--speed-raw": try speedRaw(args)
            case "--erase": try erase(args)
            case "--layout": try layout(args)
            case "--partition": try partition(args)
            case "--format-part": try formatPart(args)
            case "--delete-part": try deletePart(args)
            case "--add-part": try addPart(args)
            case "--rename": try simple(args, usage: "--rename <diskNsM> <név>", count: 2) { n, sink in try Operations.rename(n, to: args[1], sink: sink) }
            case "--mount": try simple(args, usage: "--mount <diskN|diskNsM>", count: 1) { n, sink in try Operations.setMounted(n, mounted: true, sink: sink) }
            case "--unmount": try simple(args, usage: "--unmount <diskN|diskNsM>", count: 1) { n, sink in try Operations.setMounted(n, mounted: false, sink: sink) }
            case "--eject": try simple(args, usage: "--eject <diskN>", count: 1) { n, sink in try Operations.eject(n, sink: sink) }
            case "--firstaid": try simple(args, usage: "--firstaid <diskN|diskNsM> [--repair]", count: 1) { n, sink in
                try Operations.firstAid(n, repair: args.contains("--repair"), control: control, sink: sink) }
            case "--wipe": try wipe(args)
            case "--image-save": try imageSave(args)
            case "--image-restore": try imageRestore(args)
            case "--fix-fake": try fixFake(args)
            case "--smart": try smart(args)
            case "--render-preview": MainActor.assumeIsolated { PreviewRenderer.run(args) }
            case "--help": usage()
            default:
                return false
            }
        } catch let cancelled as JobCancelled {
            print(["Megszakítva.", cancelled.note].compactMap { $0 }.joined(separator: " "))
            exit(2)
        } catch {
            print("HIBA: \(error)")
            exit(1)
        }
        return true
    }

    static func usage() {
        print("""
        DiskTools – parancssori tesztkapuk
          --list [--json]                              lemezek és kötetek
          --probe <diskN|fájl>                         gyors kapacitás-ellenőrzés (adatmegőrző)
          --fulltest <diskN|fájl> --destroy [--expect <névrészlet>] [--format ExFAT|FAT32 --name <név>]
                                                       teljes felületteszt (MINDEN ADAT TÖRLŐDIK)
          --readscan <diskN|fájl>                      csak olvasó felületvizsgálat
          --filetest <kötet útvonal|diskNsM> [--limit <MB>] [--no-remount]   fájlalapú kapacitásteszt
          --speed-file <kötet útvonal> [--size <MB>]   sebességteszt fájllal
          --speed-raw <diskN|fájl> [--write]           sebességteszt nyers eszközön
          --erase <diskN> <ExFAT|FAT32|APFS|JHFS+> <név> [MBR|GPT] --destroy [--expect <névrészlet>]
          --layout <diskN>                             partíciók és szabad területek
          --partition <diskN> <MBR|GPT|APM> <fs:név:MB|R>… --destroy [--expect <névrészlet>]
                                                       újraparticionálás; fs = ExFAT|FAT32|APFS|JHFS+|free, pl. FAT32:BOOT:256 ExFAT:Adat:R
          --format-part <diskNsM> <fs> <név> --destroy partíció újraformázása
          --delete-part <diskNsM> --destroy            partíció törlése (szabad terület lesz)
          --add-part <diskN> <fs> <név> [<MB>]         új partíció a (legnagyobb) szabad területre – csak GPT
          --rename <diskNsM> <név>   --mount <eszköz>   --unmount <eszköz>   --eject <diskN>
          --firstaid <diskN|diskNsM> [--repair]        ellenőrzés / javítás
          --wipe <diskN|fájl> [--random] --destroy [--format <fs> --name <név>]   biztonságos törlés (felülírás)
          --image-save <diskN|fájl> <célfájl> [--gzip] lemezkép mentése (SHA-256 összeggel)
          --image-restore <diskN|fájl> <képfájl> --destroy [--no-verify]   lemezkép kiírása (.img/.iso/.gz/.xz/.zip/.bz2)
          --fix-fake <diskN> <valós MB> <fs> <név> --destroy   hamis kapacitású tároló particionálása a valós méretre
          --smart <diskN>                              meghajtó-állapot (SMART)
          --selftest [mappa]                           beépített önteszt (szimulált hamis tárolókkal)
          --render-preview <mappa> […]                 a felület képernyőn kívüli kirajzolása
        """)
    }

    // MARK: - Kimenet

    /// Haladás kiírása: fázisváltáskor és kb. 2 másodpercenként egy sor.
    static func consoleSink() -> JobSink {
        var lastPhase = ""
        var lastPrint = 0.0
        let lock = NSLock()
        return { event in
            lock.lock(); defer { lock.unlock() }
            switch event {
            case .progress(let p):
                let now = monotonicNow()
                if p.phase != lastPhase || now - lastPrint > 2 {
                    lastPhase = p.phase
                    lastPrint = now
                    var line = "  [\(Fmt.num(p.fraction * 100, 0))%] \(p.phase)"
                    if p.speed > 0 { line += " – \(Fmt.speed(p.speed))" }
                    if let eta = p.eta, eta > 1 { line += ", hátra: \(Fmt.duration(eta))" }
                    print(line)
                }
            case .log(let s): print("  · \(s)")
            case .partial(let key, let value): print("  → \(key): \(Fmt.speed(value))")
            default: break
            }
        }
    }

    static func value(_ args: [String], _ name: String) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    static func isDiskName(_ s: String) -> Bool { s.hasPrefix("disk") && !s.contains("/") }

    static func node(_ bsd: String) throws -> DiskNode {
        guard let n = DiskInventory.find(bsd, in: DiskInventory.scan()) else {
            throw JobError("Nincs ilyen lemez: \(bsd)")
        }
        return n
    }

    /// Adatvesztéssel járó parancssori művelet előtt: kötelező a --destroy, és ha megadták, a névrészlet egyezése.
    static func guardDestructive(_ args: [String], disk: DiskNode?) throws {
        guard args.contains("--destroy") else {
            throw JobError("Ez a művelet minden adatot töröl. Megerősítésként add meg a --destroy kapcsolót.")
        }
        if let disk, let expect = value(args, "--expect") {
            let hay = "\(disk.mediaName) \(disk.vendor) \(disk.model) \(disk.size)"
            guard hay.localizedCaseInsensitiveContains(expect) else {
                throw JobError("A(z) \(disk.bsdName) lemez (\(disk.displayName), \(disk.size) bájt) nem egyezik a várt „\(expect)” azonosítóval – a művelet nem indul el.")
            }
        }
    }

    // MARK: - Parancsok

    static func list(json: Bool) {
        let disks = DiskInventory.scan()
        if json {
            func dict(_ n: DiskNode) -> [String: Any] {
                var d: [String: Any] = [
                    "bsd": n.bsdName, "whole": n.isWhole, "size": n.size, "blockSize": n.blockSize,
                    "content": n.content, "name": n.displayName, "protocol": n.busProtocol,
                    "internal": n.isInternal, "removable": n.removable, "diskImage": n.isDiskImage,
                    "writable": n.writable, "children": n.children.map(dict),
                ]
                if let m = n.mountPoint { d["mount"] = m }
                if let f = n.freeBytes { d["free"] = f }
                if let k = n.volumeKind { d["fs"] = k }
                return d
            }
            let data = try! JSONSerialization.data(withJSONObject: disks.map(dict), options: [.prettyPrinted, .sortedKeys])
            print(String(data: data, encoding: .utf8)!)
            return
        }
        func line(_ n: DiskNode, _ depth: Int) {
            let pad = String(repeating: "   ", count: depth)
            var s = "\(pad)\(n.bsdName)  \(n.displayName)  [\(Fmt.bytes(n.size))]"
            if n.isWhole {
                s += "  \(n.locationName), \(n.busProtocol), \(n.schemeName)"
                if n.removable { s += ", cserélhető" }
            } else {
                s += "  \(n.typeName)"
                if let m = n.mountPoint {
                    s += "  → \(m)"
                    if let f = n.freeBytes { s += " (szabad: \(Fmt.bytes(f)))" }
                }
            }
            print(s)
            n.children.forEach { line($0, depth + 1) }
        }
        disks.forEach { line($0, 0) }
    }

    static func probe(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --probe <diskN|fájl>") }
        let sink = consoleSink()
        let r: ProbeResult
        if isDiskName(target) {
            r = try Operations.quickProbe(disk: try node(target), control: control, sink: sink)
        } else {
            let device = try DeviceAccess.open(target: target, writable: true)
            r = try CapacityProbe.run(device: device, control: control, sink: sink)
        }
        print(Report.text(r))
    }

    static func fullTest(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --fulltest <diskN|fájl> --destroy") }
        let sink = consoleSink()
        let r: SurfaceResult
        if isDiskName(target) {
            let n = try node(target)
            try guardDestructive(args, disk: n)
            var plan: Operations.FormatPlan?
            if let fs = value(args, "--format").flatMap({ FileSystemChoice(rawValue: $0) }) {
                plan = Operations.FormatPlan(fileSystem: fs, name: value(args, "--name") ?? "TESZT")
            }
            r = try Operations.fullTest(disk: n, formatAfter: plan, control: control, sink: sink)
        } else {
            try guardDestructive(args, disk: nil)
            let device = try DeviceAccess.open(target: target, writable: true)
            r = try SurfaceTest.writeVerify(device: device, control: control, sink: sink)
        }
        print(Report.text(r))
    }

    static func readScan(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --readscan <diskN|fájl>") }
        let sink = consoleSink()
        let r: SurfaceResult
        if isDiskName(target) {
            r = try Operations.readScan(disk: try node(target), control: control, sink: sink)
        } else {
            let device = try DeviceAccess.open(target: target, writable: false)
            r = try SurfaceTest.readScan(device: device, control: control, sink: sink)
        }
        print(Report.text(r))
    }

    static func fileTest(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --filetest <kötet útvonal|diskNsM> [--limit <MB>]") }
        let limit = value(args, "--limit").flatMap { UInt64($0) }.map { $0 * MiB }
        let sink = consoleSink()
        let r: FileFillResult
        if isDiskName(target) {
            r = try Operations.fileTest(volume: try node(target), limitBytes: limit, control: control, sink: sink)
        } else {
            r = try FileFillTest.run(volumePath: target, bsdName: nil, limitBytes: limit, remount: false, control: control, sink: sink)
        }
        print(Report.text(r))
    }

    static func speedFile(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --speed-file <kötet útvonal|diskNsM> [--size <MB>]") }
        let size = (value(args, "--size").flatMap { UInt64($0) } ?? 256) * MiB
        let sink = consoleSink()
        let r: SpeedResult
        if isDiskName(target) {
            r = try Operations.speedFile(volume: try node(target), sizeBytes: size, control: control, sink: sink)
        } else {
            r = try SpeedTest.runFile(volumePath: target, sizeBytes: size, control: control, sink: sink)
        }
        print(Report.text(r))
    }

    static func speedRaw(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --speed-raw <diskN|fájl> [--write]") }
        let write = args.contains("--write")
        let sink = consoleSink()
        let r: SpeedResult
        if isDiskName(target) {
            r = try Operations.speedRaw(disk: try node(target), withWrite: write, control: control, sink: sink)
        } else {
            let device = try DeviceAccess.open(target: target, writable: write)
            r = try SpeedTest.runRaw(device: device, withWrite: write, control: control, sink: sink)
        }
        print(Report.text(r))
    }

    static func erase(_ args: [String]) throws {
        guard args.count >= 3, let fs = FileSystemChoice(rawValue: args[1]) else {
            throw JobError("használat: --erase <diskN> <ExFAT|FAT32|APFS|JHFS+> <név> [MBR|GPT] --destroy")
        }
        let n = try Operations.verifyIdentity(try node(args[0]))
        guard n.isWhole, n.allowsDestructive else { throw JobError("Ezen a lemezen nem végezhető törlés (belső vagy írásvédett).") }
        try guardDestructive(args, disk: n)
        let scheme = (args.count > 3 ? PartitionScheme(rawValue: args[3].uppercased()) : nil)
            ?? DiskOps.recommendedScheme(size: n.size, removable: n.removable, fileSystem: fs)
        try DiskOps.eraseDisk(whole: n.bsdName, fileSystem: fs, name: args[2], scheme: scheme, sink: consoleSink())
        print("Kész.")
    }

    // MARK: - Partíciók és eszközök

    static func show(_ report: MaintenanceReport) {
        let mark = report.tone == .good ? "✓" : (report.tone == .warn ? "!" : "✗")
        print("\(mark) \(report.title)")
        report.lines.forEach { print("  \($0)") }
    }

    static func simple(_ args: [String], usage: String, count: Int, _ work: (DiskNode, @escaping JobSink) throws -> MaintenanceReport) throws {
        guard args.count >= count, isDiskName(args[0]) else { throw JobError("használat: \(usage)") }
        show(try work(try node(args[0]), consoleSink()))
    }

    static func layout(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --layout <diskN>") }
        let n = try node(target)
        print("\(n.bsdName)  \(n.displayName)  [\(Fmt.bytes(n.size))]  \(n.schemeName)")
        for segment in n.layout {
            if let p = segment.partition {
                print("  \(p.bsdName)  @\(Fmt.bytes(segment.offset))  \(Fmt.bytes(segment.size))  \(p.typeName)  \(p.displayName)\(p.mountPoint.map { "  → \($0)" } ?? "")")
            } else {
                print("  (szabad)  @\(Fmt.bytes(segment.offset))  \(Fmt.bytes(segment.size))")
            }
        }
    }

    static func fileSystem(_ raw: String) throws -> FileSystemChoice {
        guard let fs = FileSystemChoice(rawValue: raw) ?? FileSystemChoice.allCases.first(where: { $0.rawValue.lowercased() == raw.lowercased() }) else {
            throw JobError("Ismeretlen fájlrendszer: \(raw) (ExFAT, FAT32, APFS, JHFS+)")
        }
        return fs
    }

    static func partition(_ args: [String]) throws {
        guard args.count >= 3, isDiskName(args[0]), let scheme = PartitionScheme(rawValue: args[1].uppercased()) else {
            throw JobError("használat: --partition <diskN> <MBR|GPT|APM> <fs:név:MB|R>… --destroy")
        }
        var parts: [PartitionSpec] = []
        for spec in args.dropFirst(2) where !spec.hasPrefix("--") && spec.contains(":") {
            let f = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3 else { throw JobError("Hibás partíciómegadás: \(spec) (fs:név:MB vagy fs:név:R)") }
            let size: UInt64? = f[2].uppercased() == "R" ? nil : try {
                guard let mb = Double(f[2]), mb > 0 else { throw JobError("Hibás méret: \(f[2])") }
                return UInt64(mb * 1_000_000)
            }()
            parts.append(PartitionSpec(fileSystem: f[0].lowercased() == "free" ? nil : try fileSystem(f[0]), name: f[1], sizeBytes: size))
        }
        let n = try node(args[0])
        try guardDestructive(args, disk: n)
        show(try Operations.repartition(disk: n, scheme: scheme, parts: parts, control: control, sink: consoleSink()))
    }

    static func formatPart(_ args: [String]) throws {
        guard args.count >= 3, isDiskName(args[0]) else { throw JobError("használat: --format-part <diskNsM> <fs> <név> --destroy") }
        let n = try node(args[0])
        try guardDestructive(args, disk: DiskInventory.topLevel(containing: n.bsdName, in: DiskInventory.scan()))
        show(try Operations.formatPartition(n, fileSystem: try fileSystem(args[1]), name: args[2], control: control, sink: consoleSink()))
    }

    static func deletePart(_ args: [String]) throws {
        guard args.count >= 1, isDiskName(args[0]) else { throw JobError("használat: --delete-part <diskNsM> --destroy") }
        let n = try node(args[0])
        try guardDestructive(args, disk: DiskInventory.topLevel(containing: n.bsdName, in: DiskInventory.scan()))
        show(try Operations.deletePartition(n, control: control, sink: consoleSink()))
    }

    static func addPart(_ args: [String]) throws {
        guard args.count >= 3, isDiskName(args[0]) else { throw JobError("használat: --add-part <diskN> <fs> <név> [<MB>]") }
        let n = try node(args[0])
        let size = args.count > 3 ? Double(args[3]).map { UInt64($0 * 1_000_000) } : nil
        let gap = n.layout.filter { $0.isFree }.max { $0.size < $1.size }
        show(try Operations.createPartition(on: n, freeOffset: gap?.offset ?? 0, fileSystem: try fileSystem(args[1]), name: args[2],
                                            sizeBytes: size, control: control, sink: consoleSink()))
    }

    static func formatPlan(_ args: [String]) throws -> Operations.FormatPlan? {
        guard let raw = value(args, "--format") else { return nil }
        return Operations.FormatPlan(fileSystem: try fileSystem(raw), name: value(args, "--name") ?? "Névtelen")
    }

    static func wipe(_ args: [String]) throws {
        guard let target = args.first else { throw JobError("használat: --wipe <diskN|fájl> [--random] --destroy [--format <fs> --name <név>]") }
        let random = args.contains("--random")
        if isDiskName(target) {
            let n = try node(target)
            try guardDestructive(args, disk: n)
            show(try Operations.wipe(disk: n, random: random, formatAfter: try formatPlan(args), control: control, sink: consoleSink()))
        } else {
            try guardDestructive(args, disk: nil)
            let device = try DeviceAccess.open(target: target, writable: true)
            let r = try Wiper.run(device: device, random: random, control: control, sink: consoleSink())
            print("Felülírva: \(Fmt.bytes(r.writtenBytes)), hibás: \(Fmt.bytes(r.errorBytes)), \(Fmt.speed(r.speed)).")
        }
    }

    static func imageSave(_ args: [String]) throws {
        guard args.count >= 2 else { throw JobError("használat: --image-save <diskN|fájl> <célfájl> [--gzip]") }
        let compress = args.contains("--gzip")
        if isDiskName(args[0]) {
            show(try Operations.saveImage(disk: try node(args[0]), to: args[1], compress: compress, control: control, sink: consoleSink()))
        } else {
            let device = try DeviceAccess.open(target: args[0], writable: false)
            show(Operations.describe(try ImageOps.save(device: device, to: args[1], compress: compress, control: control, sink: consoleSink())))
        }
    }

    static func imageRestore(_ args: [String]) throws {
        guard args.count >= 2 else { throw JobError("használat: --image-restore <diskN|fájl> <képfájl> --destroy [--no-verify]") }
        let verify = !args.contains("--no-verify")
        if isDiskName(args[0]) {
            let n = try node(args[0])
            try guardDestructive(args, disk: n)
            show(try Operations.restoreImage(disk: n, from: args[1], verify: verify, control: control, sink: consoleSink()))
        } else {
            try guardDestructive(args, disk: nil)
            let device = try DeviceAccess.open(target: args[0], writable: true)
            show(Operations.describe(try ImageOps.restore(device: device, from: args[1], verify: verify, control: control, sink: consoleSink())))
        }
    }

    static func fixFake(_ args: [String]) throws {
        guard args.count >= 4, isDiskName(args[0]), let mb = Double(args[1]) else {
            throw JobError("használat: --fix-fake <diskN> <valós MB> <fs> <név> --destroy")
        }
        let n = try node(args[0])
        try guardDestructive(args, disk: n)
        show(try Operations.fixFakeCapacity(disk: n, realBytes: UInt64(mb * 1_000_000), fileSystem: try fileSystem(args[2]), name: args[3],
                                            control: control, sink: consoleSink()))
    }

    static func smart(_ args: [String]) throws {
        guard let target = args.first, isDiskName(target) else { throw JobError("használat: --smart <diskN>") }
        let n = try node(target)
        let whole = DiskInventory.topLevel(containing: n.bsdName, in: DiskInventory.scan()) ?? n
        let info = Smart.query(whole.bsdName)
        if let message = info.message { print(message) }
        for row in info.rows { print("  \(row.0): \(row.1)") }
        if !info.attributes.isEmpty {
            print("  Jellemzők:")
            for a in info.attributes { print("    \(a.id)  \(a.name)  érték \(a.value) / legrosszabb \(a.worst) / küszöb \(a.threshold)  nyers: \(a.raw)\(a.failing ? "  ← HIBÁS" : "")") }
        }
    }
}

/// Eredmények szöveges összefoglalója (a parancssor és a felület „Részletek” nézete is ezt használja).
enum Report {
    static func text(_ r: ProbeResult) -> String {
        var out: [String] = []
        switch r.verdict {
        case .genuine:
            out.append(L("EREDMÉNY: a kapacitás VALÓDINAK tűnik – \(Fmt.bytes(r.announced))."))
            out.append(L("Mind a(z) \(r.samples.count) mintahely hibátlanul megőrizte az adatot a lemez teljes hosszában."))
        case .fakeLimbo:
            out.append(L("EREDMÉNY: HAMIS KAPACITÁS! A lemez \(Fmt.bytes(r.announced)) méretűnek mutatja magát, de a valós kapacitása kb. \(Fmt.bytes(r.estimatedReal))."))
            out.append(L("A valós méret feletti területre írt adat elvész."))
        case .fakeWrap:
            out.append(L("EREDMÉNY: HAMIS KAPACITÁS! A lemez \(Fmt.bytes(r.announced)) méretűnek mutatja magát, de a valós kapacitása kb. \(Fmt.bytes(r.estimatedReal))."))
            out.append(L("A címzés körbefordul: a valós méret feletti írás a lemez elejét írja felül."))
        case .damaged:
            out.append(L("EREDMÉNY: HIBÁS TÁROLÓ. \(r.badSamples) mintahely a(z) \(r.samples.count)-ból nem őrizte meg az adatot, szórtan a lemezen."))
        }
        if r.isFake, r.precision > 0 {
            out.append(L("A becslés pontossága: ± \(Fmt.bytes(r.precision))."))
        }
        out.append(L("Minták: \(r.samples.count) db, ebből hibás: \(r.badSamples). Kiírt mennyiség: \(Fmt.bytes(r.bytesWritten))."))
        out.append(L("Mért sebesség (szórt blokkokon): olvasás \(Fmt.speed(r.readSpeed)), írás \(Fmt.speed(r.writeSpeed))."))
        out.append(r.restored ? L("Az eredeti adatok visszaállítva.") : L("FIGYELEM: az eredeti adatok visszaállítása nem volt teljes (\(r.restoreFailures) hely)."))
        out.append(contentsOf: r.notes)
        out.append(L("Időtartam: \(Fmt.duration(r.duration))."))
        return out.joined(separator: "\n")
    }

    static func text(_ r: SurfaceResult) -> String {
        var out: [String] = []
        if !r.destructive {
            if r.readErrorBytes == 0 {
                out.append(L("EREDMÉNY: a teljes felület (\(Fmt.bytes(r.announced))) hibátlanul olvasható."))
            } else {
                out.append(L("EREDMÉNY: OLVASÁSI HIBÁK – \(Fmt.bytes(r.readErrorBytes)) nem olvasható."))
            }
        } else if r.isPerfect {
            out.append(L("EREDMÉNY: HIBÁTLAN – a teljes \(Fmt.bytes(r.announced)) kapacitás valódi és jól működik."))
        } else if r.looksFake {
            out.append(L("EREDMÉNY: HAMIS KAPACITÁS! A(z) \(Fmt.bytes(r.announced)) méretűnek mutatott lemezből csak \(Fmt.bytes(r.okBytes)) tárol megbízhatóan."))
        } else {
            out.append(L("EREDMÉNY: HIBÁS TÁROLÓ – \(Fmt.bytes(r.lostBytes)) sérült vagy elveszett a(z) \(Fmt.bytes(r.announced))-ból."))
        }
        if r.destructive {
            out.append(L("Hibátlan: \(Fmt.bytes(r.okBytes)) (\(Fmt.exactBytes(r.okBytes)))"))
            if r.lostBytes > 0 {
                out.append(L("Elveszett / sérült: \(Fmt.bytes(r.lostBytes))"))
                if r.emptyBytes > 0 { out.append(L("  – üresen jött vissza (elveszett írás): \(Fmt.bytes(r.emptyBytes))")) }
                if r.aliasBytes > 0 { out.append(L("  – más cím adata jött vissza (körbeforduló címzés): \(Fmt.bytes(r.aliasBytes))")) }
                if r.corruptBytes > 0 { out.append(L("  – sérült adat: \(Fmt.bytes(r.corruptBytes))")) }
                if r.writeErrorBytes > 0 { out.append(L("  – írási hiba: \(Fmt.bytes(r.writeErrorBytes))")) }
                if r.readErrorBytes > 0 { out.append(L("  – olvasási hiba: \(Fmt.bytes(r.readErrorBytes))")) }
            }
        }
        if let f = r.firstErrorOffset { out.append(L("Az első hiba helye: \(Fmt.bytes(f)) (\(Fmt.exactBytes(f)))")) }
        if r.writeSpeed > 0 { out.append(L("Átlagos írási sebesség: \(Fmt.speed(r.writeSpeed))")) }
        if r.readSpeed > 0 { out.append(L("Átlagos olvasási sebesség: \(Fmt.speed(r.readSpeed))")) }
        out.append(contentsOf: r.notes)
        out.append(L("Időtartam: \(Fmt.duration(r.duration))."))
        return out.joined(separator: "\n")
    }

    static func text(_ r: FileFillResult) -> String {
        var out: [String] = []
        if r.isPerfect {
            out.append(L("EREDMÉNY: HIBÁTLAN – a kiírt \(Fmt.bytes(r.writtenBytes)) teljes egészében visszaolvasható."))
        } else if Double(r.lostBytes) > Double(r.writtenBytes) * 0.02, (r.aliasBytes + r.emptyBytes + r.missingBytes) >= r.corruptBytes {
            out.append(L("EREDMÉNY: HAMIS KAPACITÁS gyanúja! A kiírt \(Fmt.bytes(r.writtenBytes))-ból csak \(Fmt.bytes(r.okBytes)) olvasható vissza hibátlanul."))
        } else {
            out.append(L("EREDMÉNY: HIBÁS TÁROLÓ – \(Fmt.bytes(r.lostBytes)) sérült vagy elveszett a kiírt \(Fmt.bytes(r.writtenBytes))-ból."))
        }
        out.append(L("Kiírva: \(Fmt.bytes(r.writtenBytes)) (\(r.fileCount) tesztfájl), hibátlan: \(Fmt.bytes(r.okBytes))."))
        if r.lostBytes > 0 {
            if r.emptyBytes > 0 { out.append(L("  – üresen jött vissza: \(Fmt.bytes(r.emptyBytes))")) }
            if r.aliasBytes > 0 { out.append(L("  – más hely adata jött vissza: \(Fmt.bytes(r.aliasBytes))")) }
            if r.corruptBytes > 0 { out.append(L("  – sérült adat: \(Fmt.bytes(r.corruptBytes))")) }
            if r.readErrorBytes > 0 { out.append(L("  – olvasási hiba: \(Fmt.bytes(r.readErrorBytes))")) }
            if r.missingBytes > 0 { out.append(L("  – hiányzó adat: \(Fmt.bytes(r.missingBytes))")) }
        }
        if let f = r.firstErrorOffset { out.append(L("Az első hiba helye a kiírt adatban: \(Fmt.bytes(f)).")) }
        out.append(L("Átlagos írási sebesség: \(Fmt.speed(r.writeSpeed)), olvasási: \(Fmt.speed(r.readSpeed))."))
        out.append(r.remounted ? L("Az ellenőrzés előtt a kötet újra lett csatolva (a visszaolvasás az eszközről jött).") : L("A kötet nem lett újracsatolva az ellenőrzés előtt."))
        out.append(contentsOf: r.notes)
        out.append(L("Időtartam: \(Fmt.duration(r.duration))."))
        return out.joined(separator: "\n")
    }

    static func text(_ r: SpeedResult) -> String {
        var out: [String] = []
        out.append(L("Sebességteszt – \(r.mode == .file ? L("kötet (fájl)") : L("nyers eszköz")): \(r.target), tesztméret: \(Fmt.bytes(r.testBytes))"))
        if let v = r.seqRead { out.append(L("  Szekvenciális olvasás:  \(Fmt.speed(v))")) }
        if let v = r.seqWrite { out.append(L("  Szekvenciális írás:     \(Fmt.speed(v))")) }
        if let v = r.rndRead { out.append(L("  Véletlen 4K olvasás:    \(Fmt.speed(v))  (\(Fmt.iops(r.rndReadIOPS ?? 0)))")) }
        if let v = r.rndWrite { out.append(L("  Véletlen 4K írás:       \(Fmt.speed(v))  (\(Fmt.iops(r.rndWriteIOPS ?? 0)))")) }
        out.append(contentsOf: r.notes)
        out.append(L("Időtartam: \(Fmt.duration(r.duration))."))
        return out.joined(separator: "\n")
    }
}
