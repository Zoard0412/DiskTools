import Foundation
import Compression

/// Beépített önteszt: a tesztalgoritmusokat szimulált (valódi és többféleképpen hamisított) tárolókon,
/// valamint ideiglenes fájlokon futtatja végig. Valódi lemezhez nem nyúl.
enum SelfTest {
    private static var failures = 0
    private static var passed = 0

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool, _ detail: @autoclosure () -> String = "") {
        if condition() {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failures += 1
            let d = detail()
            print("  ✗ \(name)\(d.isEmpty ? "" : " – \(d)")")
        }
    }

    private static let quiet: JobSink = { _ in }

    static func run(_ args: [String]) -> Bool {
        let base = args.first ?? NSTemporaryDirectory()
        let dir = (base as NSString).appendingPathComponent("disktools-selftest-\(getpid())")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        SpeedTest.randomSeconds = 0.5

        section("Tesztminta") { pattern() }
        section("Gyors kapacitás-ellenőrzés (szimulált tárolók)") { try probes() }
        section("Teljes felületteszt (szimulált tárolók)") { try surfaces() }
        section("Fájlra épülő eszköz") { try fileDevice(dir) }
        section("Fájlalapú kapacitásteszt") { try fileFill(dir) }
        section("Sebességteszt") { try speed(dir) }
        section("Particionálás (paraméterek és ellenőrzések)") { partitioning() }
        section("Biztonságos törlés") { try wiping(dir) }
        section("Lemezkép mentése és visszaírása") { try images(dir) }
        section("Hibatűrés és határesetek") { try robustness() }
        section("Lemezkép-formátumok") { try imageFormats(dir) }
        section("SMART-adatok értelmezése") { smart() }
        section("Felület frissítése") { eventBuffer() }
        section("Nyelvek") { languages() }
        section("Lemezlista") { inventory() }

        print("\n\(passed) sikeres, \(failures) sikertelen ellenőrzés.")
        return failures == 0
    }

    private static func section(_ title: String, _ body: () throws -> Void) {
        print("\n▸ \(title)")
        do {
            try body()
        } catch {
            failures += 1
            print("  ✗ váratlan hiba: \(error)")
        }
    }

    // MARK: - Minta

    private static func pattern() {
        let n = 1 << 20
        let a = AlignedBuffer(size: n), s = AlignedBuffer(size: n)
        Pattern.fill(a.ptr, count: n, offset: 4096, seed: 77)
        var v = Pattern.verify(a.ptr, count: n, offset: 4096, seed: 77, scratch: s.ptr)
        check("kiírt minta hibátlanul ellenőrizhető", v.allOK && v.okSectors == n / 512)

        a.ptr.storeBytes(of: 0xAB, toByteOffset: 5000, as: UInt8.self)
        v = Pattern.verify(a.ptr, count: n, offset: 4096, seed: 77, scratch: s.ptr)
        check("egyetlen sérült bájt egy sérült szektort ad", v.corruptSectors == 1 && v.okSectors == n / 512 - 1,
              "sérült: \(v.corruptSectors)")
        check("az első hiba helye pontos", v.firstBadOffset == 4096 + 4608, "\(String(describing: v.firstBadOffset))")

        Pattern.fill(a.ptr, count: n, offset: 1 << 30, seed: 77)
        v = Pattern.verify(a.ptr, count: n, offset: 4096, seed: 77, scratch: s.ptr)
        check("más címről származó adatot idegenként ismeri fel", v.aliasSectors == n / 512 && v.aliasSource == 1 << 30)

        memset(a.ptr, 0xFF, n)
        v = Pattern.verify(a.ptr, count: n, offset: 4096, seed: 77, scratch: s.ptr)
        check("csupa 0xFF adat üresnek számít", v.emptySectors == n / 512)

        let big = 64 << 20
        let b = AlignedBuffer(size: big)
        let t0 = monotonicNow()
        for i in 0..<8 { Pattern.fill(b.ptr, count: big, offset: UInt64(i) * UInt64(big), seed: 5) }
        let gbps = Double(big * 8) / (monotonicNow() - t0) / 1e9
        check("a mintagenerálás elég gyors (≥ 1 GB/s)", gbps >= 1, Fmt.num(gbps, 2) + " GB/s")
        print("    mintagenerálás: \(Fmt.num(gbps, 2)) GB/s")
    }

    // MARK: - Gyors próba

    private static func runProbe(_ device: SimulatedFlash) throws -> ProbeResult {
        try CapacityProbe.run(device: device, control: JobControl(), randomSeed: 12345, sink: quiet)
    }

    private static func near(_ a: UInt64, _ b: UInt64, _ tolerance: UInt64) -> Bool {
        (a > b ? a - b : b - a) <= tolerance
    }

    private static func probes() throws {
        // Valódi 8 GiB
        var dev = SimulatedFlash(announced: 8 * GiB, real: 8 * GiB, mode: .genuine)
        var r = try runProbe(dev)
        check("valódi 8 GiB → valódi", r.verdict == .genuine && r.estimatedReal == 8 * GiB && r.restored, "\(r.verdict)")
        print("    \(r.samples.count) minta, \(Fmt.bytes(r.bytesWritten)) kiírva")

        // Tartalom megőrzése: előre feltöltött kis eszközön a próba után minden bájt változatlan.
        let small = SimulatedFlash(announced: 64 * MiB, real: 64 * MiB, mode: .genuine)
        let chunk = Int(MiB)
        let buf = AlignedBuffer(size: chunk), scratch = AlignedBuffer(size: chunk)
        for i in 0..<64 {
            Pattern.fill(buf.ptr, count: chunk, offset: UInt64(i) * MiB, seed: 999)
            try small.write(at: UInt64(i) * MiB, from: buf.ptr, count: chunk)
        }
        r = try runProbe(small)
        var intact = true
        for i in 0..<64 {
            try small.read(at: UInt64(i) * MiB, into: buf.ptr, count: chunk)
            if !Pattern.verify(buf.ptr, count: chunk, offset: UInt64(i) * MiB, seed: 999, scratch: scratch.ptr).allOK { intact = false }
        }
        check("a próba után az eredeti tartalom bájtra azonos", intact && r.verdict == .genuine && r.restored)

        // Megszakítás közben is visszaállít
        let cancelDev = SimulatedFlash(announced: 64 * MiB, real: 64 * MiB, mode: .genuine)
        for i in 0..<64 {
            Pattern.fill(buf.ptr, count: chunk, offset: UInt64(i) * MiB, seed: 999)
            try cancelDev.write(at: UInt64(i) * MiB, from: buf.ptr, count: chunk)
        }
        let control = JobControl()
        var cancelled = false
        do {
            _ = try CapacityProbe.run(device: cancelDev, control: control, randomSeed: 1) { event in
                if case .progress(let p) = event, p.phase.hasPrefix("Visszaolvasás") { control.cancel() }
            }
        } catch is JobCancelled {
            cancelled = true
        }
        intact = true
        for i in 0..<64 {
            try cancelDev.read(at: UInt64(i) * MiB, into: buf.ptr, count: chunk)
            if !Pattern.verify(buf.ptr, count: chunk, offset: UInt64(i) * MiB, seed: 999, scratch: scratch.ptr).allOK { intact = false }
        }
        check("megszakításkor is visszaállítja az eredeti tartalmat", cancelled && intact, "megszakítva: \(cancelled), ép: \(intact)")

        // Hamis: 64 GiB-nak mutatott, valójában 7,5 GiB (az írás elvész)
        let real1 = 7 * GiB + 512 * MiB
        dev = SimulatedFlash(announced: 64 * GiB, real: real1, mode: .limbo)
        r = try runProbe(dev)
        check("64 GiB-nak hazudott 7,5 GiB (elvesző írás) → hamis, pontos határ",
              r.verdict == .fakeLimbo && near(r.estimatedReal, real1, 2 * MiB), "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")

        // Ugyanez nullákat visszaadó eszközzel és írási gyorsítótárral
        dev = SimulatedFlash(announced: 64 * GiB, real: real1, mode: .limbo)
        dev.limboFill = 0
        dev.cacheBytes = 8 * Int(MiB)
        r = try runProbe(dev)
        check("8 MB-os írási gyorsítótár nem téveszti meg",
              r.verdict == .fakeLimbo && near(r.estimatedReal, real1, 2 * MiB), "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")

        // Nem kerek valós méret
        let real2 = 3 * GiB + 137 * MiB + 65536 * 3
        dev = SimulatedFlash(announced: 32 * GiB, real: real2, mode: .limbo)
        r = try runProbe(dev)
        check("32 GiB-nak hazudott ~3,13 GiB → hamis, pontos határ",
              r.verdict == .fakeLimbo && near(r.estimatedReal, real2, 2 * MiB), "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal)), valós: \(Fmt.bytes(real2))")

        // Körbeforduló címzés
        dev = SimulatedFlash(announced: 32 * GiB, real: 8 * GiB, mode: .wrap(8 * GiB))
        r = try runProbe(dev)
        check("32 GiB-nak hazudott 8 GiB (körbeforduló címzés) → hamis, 8 GiB",
              r.verdict == .fakeWrap && r.estimatedReal == 8 * GiB, "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")

        // Körbefordulás + a modulus alatt is hiányzó terület
        dev = SimulatedFlash(announced: 64 * GiB, real: 6 * GiB, mode: .wrap(16 * GiB))
        r = try runProbe(dev)
        check("körbefordulás 16 GiB-nál, valós 6 GiB → hamis, ~6 GiB",
              r.verdict == .fakeWrap && near(r.estimatedReal, 6 * GiB, 2 * MiB), "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")

        // Körbefordulás gyorsítótárral
        dev = SimulatedFlash(announced: 128 * GiB, real: 4 * GiB, mode: .wrap(4 * GiB))
        dev.cacheBytes = 4 * Int(MiB)
        r = try runProbe(dev)
        check("128 GiB-nak hazudott 4 GiB (körbefordulás + gyorsítótár) → hamis, 4 GiB",
              r.verdict == .fakeWrap && r.estimatedReal == 4 * GiB, "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")

        // Elenyésző valós méret (a legelső minta alatt van a határ)
        dev = SimulatedFlash(announced: 16 * GiB, real: 32 * MiB, mode: .limbo)
        r = try runProbe(dev)
        check("16 GiB-nak hazudott 32 MiB → hamis, ~32 MiB",
              r.verdict == .fakeLimbo && near(r.estimatedReal, 32 * MiB, 2 * MiB), "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")

        // Hibás blokkok valódi kapacitás mellett
        dev = SimulatedFlash(announced: 4 * GiB, real: 4 * GiB, mode: .genuine)
        dev.badRanges = [(1 * GiB)..<(1 * GiB + 300 * MiB), (3 * GiB)..<(3 * GiB + 100 * MiB)]
        r = try runProbe(dev)
        check("szórt hibás blokkok → hibás tároló (nem hamis kapacitás)", r.verdict == .damaged, "\(r.verdict), hibás minták: \(r.badSamples)")

        // I/O hibát adó vég
        dev = SimulatedFlash(announced: 8 * GiB, real: 8 * GiB, mode: .genuine)
        dev.errorRanges = [(2 * GiB)..<(8 * GiB)]
        r = try runProbe(dev)
        check("2 GiB felett I/O hibát adó eszköz → hamis, ~2 GiB",
              r.isFake && near(r.estimatedReal, 2 * GiB, 2 * MiB), "\(r.verdict), becslés: \(Fmt.bytes(r.estimatedReal))")
    }

    // MARK: - Felületteszt

    private static func surfaces() throws {
        var dev = SimulatedFlash(announced: 96 * MiB, real: 96 * MiB, mode: .genuine)
        var r = try SurfaceTest.writeVerify(device: dev, control: JobControl(), sink: quiet)
        check("valódi 96 MiB → hibátlan", r.isPerfect && r.okBytes == 96 * MiB)
        check("a felületi térkép minden cellája jó", r.cells.allSatisfy { $0 == CellState.ok })

        dev = SimulatedFlash(announced: 96 * MiB, real: 40 * MiB, mode: .limbo)
        r = try SurfaceTest.writeVerify(device: dev, control: JobControl(), sink: quiet)
        check("96 MiB-nak hazudott 40 MiB → pontosan 40 MiB hibátlan",
              r.okBytes == 40 * MiB && r.emptyBytes == 56 * MiB && r.looksFake && r.firstErrorOffset == 40 * MiB,
              "jó: \(r.okBytes), üres: \(r.emptyBytes)")

        dev = SimulatedFlash(announced: 96 * MiB, real: 32 * MiB, mode: .wrap(32 * MiB))
        r = try SurfaceTest.writeVerify(device: dev, control: JobControl(), sink: quiet)
        check("körbeforduló 32 MiB → pontosan 32 MiB hibátlan, a többi idegen adat",
              r.okBytes == 32 * MiB && r.aliasBytes == 64 * MiB && r.looksFake, "jó: \(r.okBytes), idegen: \(r.aliasBytes)")

        dev = SimulatedFlash(announced: 96 * MiB, real: 96 * MiB, mode: .genuine)
        dev.badRanges = [(10 * MiB)..<(10 * MiB + 8192)]
        r = try SurfaceTest.writeVerify(device: dev, control: JobControl(), sink: quiet)
        check("kis hibás terület → hibás tároló, nem hamis", !r.isPerfect && !r.looksFake && r.corruptBytes > 0 && r.corruptBytes <= 65536,
              "sérült: \(r.corruptBytes)")

        dev = SimulatedFlash(announced: 96 * MiB, real: 96 * MiB, mode: .genuine)
        dev.errorRanges = [(50 * MiB)..<(50 * MiB + 65536)]
        let scan = try SurfaceTest.readScan(device: dev, control: JobControl(), sink: quiet)
        check("olvasó vizsgálat a hibás 64 kB-ot pontosan behatárolja", scan.readErrorBytes == 65536 && scan.firstErrorOffset == 50 * MiB,
              "hibás: \(scan.readErrorBytes)")
    }

    // MARK: - Fájl mint eszköz

    private static func fileDevice(_ dir: String) throws {
        let path = (dir as NSString).appendingPathComponent("eszkoz.img")
        FileManager.default.createFile(atPath: path, contents: nil)
        let fh = FileHandle(forWritingAtPath: path)!
        try fh.truncate(atOffset: 48 * MiB)
        try fh.close()
        var device = try DeviceAccess.open(target: path, writable: true)
        check("fájl megnyitása eszközként", device.size == 48 * MiB && !device.isRawDevice)
        let r = try SurfaceTest.writeVerify(device: device, control: JobControl(), sink: quiet)
        check("teljes írás–ellenőrzés fájlon hibátlan", r.isPerfect && r.writeSpeed > 0 && r.readSpeed > 0)
        let p = try CapacityProbe.run(device: device, control: JobControl(), sink: quiet)
        check("gyors próba fájlon → valódi", p.verdict == .genuine && p.restored)
        device.close()
        device = try DeviceAccess.open(target: path, writable: false)
        let scan = try SurfaceTest.readScan(device: device, control: JobControl(), sink: quiet)
        check("olvasó vizsgálat fájlon hibátlan", scan.readErrorBytes == 0 && scan.okBytes == 48 * MiB)
        device.close()
    }

    // MARK: - Fájlalapú teszt

    private static func fileFill(_ dir: String) throws {
        let r = try FileFillTest.run(volumePath: dir, bsdName: nil, limitBytes: 40 * MiB, remount: false,
                                     control: JobControl(), sink: quiet)
        check("40 MiB kiírása és visszaolvasása hibátlan", r.isPerfect && r.writtenBytes == 40 * MiB, "kiírva: \(r.writtenBytes), jó: \(r.okBytes)")
        let leftover = (dir as NSString).appendingPathComponent(FileFillTest.folderName)
        check("a tesztfájlok a végén törlődnek", !FileManager.default.fileExists(atPath: leftover))

        let control = JobControl()
        var cancelled = false
        do {
            _ = try FileFillTest.run(volumePath: dir, bsdName: nil, limitBytes: 64 * MiB, remount: false, control: control) { event in
                if case .progress(let p) = event, p.fraction > 0.2 { control.cancel() }
            }
        } catch is JobCancelled {
            cancelled = true
        }
        check("megszakításkor is törli a tesztfájlokat", cancelled && !FileManager.default.fileExists(atPath: leftover))
    }

    // MARK: - Sebesség

    private static func speed(_ dir: String) throws {
        let r = try SpeedTest.runFile(volumePath: dir, sizeBytes: 32 * MiB, control: JobControl(), sink: quiet)
        check("fájlos sebességteszt mind a négy értéket megadja",
              (r.seqWrite ?? 0) > 0 && (r.seqRead ?? 0) > 0 && (r.rndWrite ?? 0) > 0 && (r.rndRead ?? 0) > 0)
        print("    " + Report.text(r).replacingOccurrences(of: "\n", with: "\n    "))
        check("a tesztfájl törlődik", !FileManager.default.fileExists(atPath: (dir as NSString).appendingPathComponent(SpeedTest.fileName)))

        let path = (dir as NSString).appendingPathComponent("sebesseg.img")
        FileManager.default.createFile(atPath: path, contents: nil)
        let fh = FileHandle(forWritingAtPath: path)!
        try fh.truncate(atOffset: 96 * MiB)
        try fh.close()
        let device = try DeviceAccess.open(target: path, writable: true)
        // Ismert tartalom, hogy az „adatmegőrző” írásteszt után ellenőrizni lehessen.
        let chunk = Int(MiB)
        let buf = AlignedBuffer(size: chunk), scratch = AlignedBuffer(size: chunk)
        for i in 0..<96 {
            Pattern.fill(buf.ptr, count: chunk, offset: UInt64(i) * MiB, seed: 4242)
            try device.write(at: UInt64(i) * MiB, from: buf.ptr, count: chunk)
        }
        let raw = try SpeedTest.runRaw(device: device, withWrite: true, control: JobControl(), sink: quiet)
        check("nyers sebességteszt mind a négy értéket megadja",
              (raw.seqWrite ?? 0) > 0 && (raw.seqRead ?? 0) > 0 && (raw.rndWrite ?? 0) > 0 && (raw.rndRead ?? 0) > 0)
        var intact = true
        for i in 0..<96 {
            try device.read(at: UInt64(i) * MiB, into: buf.ptr, count: chunk)
            if !Pattern.verify(buf.ptr, count: chunk, offset: UInt64(i) * MiB, seed: 4242, scratch: scratch.ptr).allOK { intact = false }
        }
        check("az adatmegőrző írásteszt után a tartalom bájtra azonos", intact)
        device.close()
    }

    // MARK: - Partíciók, törlés, lemezkép, SMART

    private static func partitioning() {
        let parts = [PartitionSpec(fileSystem: .fat32, name: "boot rész", sizeBytes: 256_000_000),
                     PartitionSpec(fileSystem: nil, name: "", sizeBytes: 100_000_000),
                     PartitionSpec(fileSystem: .exfat, name: "Árvíztűrő tükörfúrógép", sizeBytes: nil)]
        let args = DiskOps.partitionArguments(whole: "disk99", scheme: .gpt, parts: parts)
        check("a particionáló parancs paraméterei helyesek",
              args == ["partitionDisk", "disk99", "3", "GPT", "FAT32", "BOOT RESZ", "256000000B", "Free Space", "none", "100000000B", "ExFAT", "Árvíztűr", "R"],
              args.joined(separator: " | "))
        check("FAT32 név: nagybetűs, ékezet nélküli, legfeljebb 11 karakter", FileSystemChoice.fat32.sanitizedName("Kész kártya hosszú") == "KESZ KARTYA")
        check("exFAT név: bontott alakban legfeljebb 11 egység",
              FileSystemChoice.exfat.sanitizedName("Árvíztűrő tükörfúrógép").decomposedStringWithCanonicalMapping.utf16.count <= 11)
        func rejects(_ parts: [PartitionSpec], _ scheme: PartitionScheme, _ size: UInt64 = 16_000_000_000) -> Bool {
            do { try Operations.validate(parts: parts, scheme: scheme, diskSize: size); return false } catch { return true }
        }
        let one = PartitionSpec(fileSystem: .exfat, name: "A", sizeBytes: nil)
        check("érvényes elrendezés elfogadva", !rejects([one], .mbr) && !rejects(parts, .gpt))
        check("üres elrendezés elutasítva", rejects([], .gpt))
        check("MBR-en 4-nél több partíció elutasítva", rejects((0..<5).map { PartitionSpec(fileSystem: .fat32, name: "P\($0)", sizeBytes: 1_000_000_000) }, .mbr))
        check("APFS csak GPT-n fogadható el", rejects([PartitionSpec(fileSystem: .apfs, name: "A", sizeBytes: nil)], .mbr)
              && !rejects([PartitionSpec(fileSystem: .apfs, name: "A", sizeBytes: nil)], .gpt))
        check("a lemeznél nagyobb összméret elutasítva", rejects([PartitionSpec(fileSystem: .exfat, name: "A", sizeBytes: 10_000_000_000),
                                                                  PartitionSpec(fileSystem: .exfat, name: "B", sizeBytes: 10_000_000_000)], .gpt))
        check("két „maradék” partíció elutasítva", rejects([one, PartitionSpec(fileSystem: .fat32, name: "B", sizeBytes: nil)], .gpt))
        check("csak szabad területből álló elrendezés elutasítva", rejects([PartitionSpec(fileSystem: nil, name: "", sizeBytes: nil)], .gpt))
        var row = LayoutRow(sizeText: "0,5")
        check("a szerkesztő mérete tizedesvesszővel is értelmezhető", row.sizeBytes == 500_000_000 && row.sizeIsValid)
        row.sizeText = "abc"
        check("az értelmezhetetlen méret hibásnak számít", !row.sizeIsValid)
    }

    private static func isUniform(_ device: BlockDevice, byte: UInt8?) throws -> Bool {
        let chunk = Int(MiB)
        let buf = AlignedBuffer(size: chunk)
        var offset: UInt64 = 0
        var zeroOnly = true, nonZeroSeen = false
        while offset < device.size {
            let n = Int(min(UInt64(chunk), device.size - offset))
            try device.read(at: offset, into: buf.ptr, count: n)
            let bytes = UnsafeRawBufferPointer(start: buf.ptr, count: n)
            if bytes.contains(where: { $0 != 0 }) { zeroOnly = false; nonZeroSeen = true }
            offset += UInt64(n)
        }
        return byte == 0 ? zeroOnly : nonZeroSeen
    }

    private static func wiping(_ dir: String) throws {
        let path = (dir as NSString).appendingPathComponent("wipe.img")
        FileManager.default.createFile(atPath: path, contents: nil)
        let fh = FileHandle(forWritingAtPath: path)!
        try fh.truncate(atOffset: 24 * MiB + 4096)
        try fh.close()
        let device = try DeviceAccess.open(target: path, writable: true)
        let buf = AlignedBuffer(size: Int(MiB))
        Pattern.fill(buf.ptr, count: Int(MiB), offset: 0, seed: 9)
        try device.write(at: 20 * MiB, from: buf.ptr, count: Int(MiB))
        let random = try Wiper.run(device: device, random: true, control: JobControl(), sink: quiet)
        check("véletlen felülírás a teljes eszközön", random.isComplete && random.writtenBytes == device.size)
        try device.read(at: 20 * MiB, into: buf.ptr, count: Int(MiB))
        let scratch = AlignedBuffer(size: Int(MiB))
        check("a régi tartalom a felülírás után nem olvasható vissza",
              Pattern.verify(buf.ptr, count: Int(MiB), offset: 0, seed: 9, scratch: scratch.ptr).okSectors == 0)
        let zero = try Wiper.run(device: device, random: false, control: JobControl(), sink: quiet)
        let allZero = try isUniform(device, byte: 0)
        check("nullázás után az eszköz csupa nulla", zero.isComplete && allZero)
        device.close()

        let broken = SimulatedFlash(announced: 64 * MiB, real: 64 * MiB, mode: .genuine)
        broken.errorRanges = [(8 * MiB)..<(12 * MiB)]
        let partial = try Wiper.run(device: broken, random: false, control: JobControl(), sink: quiet)
        check("az írási hibás terület mérete megjelenik az eredményben", !partial.isComplete && partial.errorBytes == 4 * MiB)

        let control = JobControl()
        var cancelled = false
        do {
            // A szimulált tároló túl gyors a ritkított haladásjelzéshez, ezért az első jelzésnél szakítunk meg.
            _ = try Wiper.run(device: SimulatedFlash(announced: 256 * MiB, real: 256 * MiB, mode: .genuine), random: true, control: control) { event in
                if case .progress = event { control.cancel() }
            }
        } catch is JobCancelled { cancelled = true }
        check("a törlés megszakítható", cancelled)
    }

    // MARK: - Hibatűrés

    private static func robustness() throws {
        // Párhuzamos mintakészítés: bájtra ugyanaz, mint az egyszálú.
        let n = 4 * Int(MiB)
        let a = AlignedBuffer(size: n), b = AlignedBuffer(size: n), scratch = AlignedBuffer(size: n)
        Pattern.fill(a.ptr, count: n, offset: 7 * MiB, seed: 3)
        Pattern.fillParallel(b.ptr, count: n, offset: 7 * MiB, seed: 3)
        check("a párhuzamos minta azonos az egyszálúval", memcmp(a.ptr, b.ptr, n) == 0)
        memset(b.ptr + 3 * Int(MiB) + 1024, 0, 512)
        let v = Pattern.verifyParallel(b.ptr, count: n, offset: 7 * MiB, seed: 3, scratch: scratch.ptr)
        check("a párhuzamos ellenőrzés pontosan megadja a hiba helyét",
              v.badSectors == 1 && v.emptySectors == 1 && v.okSectors == n / 512 - 1 && v.firstBadOffset == 10 * MiB + 1024)

        // Egyetlen hibás szektor: csak a környezete számít hibásnak, és csak egyszer.
        let spot = SimulatedFlash(announced: 256 * MiB, real: 256 * MiB, mode: .genuine)
        spot.errorRanges = [(100 * MiB)..<(100 * MiB + 4096)]
        let s = try SurfaceTest.writeVerify(device: spot, control: JobControl(), sink: quiet)
        check("egy hibás folt nem számít kétszer, és 64 kB-ra szűkül",
              s.lostBytes == 65536 && s.okBytes + s.lostBytes == s.announced && s.firstErrorOffset == 100 * MiB, "\(s.lostBytes), \(s.okBytes)")
        let wiped = SimulatedFlash(announced: 256 * MiB, real: 256 * MiB, mode: .genuine)
        wiped.errorRanges = spot.errorRanges
        let w = try Wiper.run(device: wiped, random: false, control: JobControl(), sink: quiet)
        check("a törlés a hibás folt környezetét is felülírja", w.errorBytes == 65536 && w.writtenBytes == 256 * MiB - 65536, "\(w.errorBytes)")
        let worn = SimulatedFlash(announced: 256 * MiB, real: 256 * MiB, mode: .genuine)
        worn.errorRanges = [(64 * MiB)..<(96 * MiB)]
        let e = try SurfaceTest.writeVerify(device: worn, control: JobControl(), sink: quiet)
        check("a puszta I/O hiba nem minősül hamis kapacitásnak", !e.looksFake && !e.isPerfect && e.lostBytes == 32 * MiB)

        // Megszakított gyors próba: az eredeti adat visszakerül; ha nem lehetséges, arról szól.
        func cancelledProbe(_ device: SimulatedFlash, dying: Bool = false) -> JobCancelled? {
            let control = JobControl()
            do {
                _ = try CapacityProbe.run(device: device, control: control, randomSeed: 11) { event in
                    if case .progress(let p) = event, p.phase.hasPrefix("Visszaolvasás") {
                        if dying { device.errorRanges = [0..<device.size] }   // a kártya menet közben elromlik
                        control.cancel()
                    }
                }
            } catch { return error as? JobCancelled }
            return nil
        }
        let good = SimulatedFlash(announced: 256 * MiB, real: 256 * MiB, mode: .genuine)
        for i in 0..<64 {
            Pattern.fill(a.ptr, count: n, offset: UInt64(i * n), seed: 21)
            try good.write(at: UInt64(i * n), from: a.ptr, count: n)
        }
        let quietCancel = cancelledProbe(good)
        var intact = true
        for i in 0..<64 {
            try good.read(at: UInt64(i * n), into: a.ptr, count: n)
            if !Pattern.verify(a.ptr, count: n, offset: UInt64(i * n), seed: 21, scratch: scratch.ptr).allOK { intact = false }
        }
        check("megszakított próba után az eredeti adat hiánytalan", quietCancel != nil && quietCancel?.note == nil && intact)
        let bad = cancelledProbe(good, dying: true)
        check("a sikertelen visszaállításra megszakításkor is figyelmeztet", bad?.note?.contains("FIGYELEM") == true)

        // Méretek és korlátok
        check("a túl nagy vagy értelmetlen méret nem okoz hibát",
              ["1e30", "99999999999999999999", "inf", "nan", "-3", "0", ""].allSatisfy { LayoutRow.bytes(fromGB: $0) == nil })
        func rejects(_ parts: [PartitionSpec], _ scheme: PartitionScheme, _ size: UInt64) -> Bool {
            do { try Operations.validate(parts: parts, scheme: scheme, diskSize: size); return false } catch { return true }
        }
        let tb: UInt64 = 1_000_000_000_000
        let ex = [PartitionSpec(fileSystem: .exfat, name: "A", sizeBytes: nil)], fat = [PartitionSpec(fileSystem: .fat32, name: "A", sizeBytes: nil)]
        check("MBR 2 TB felett elutasítva, GPT elfogadva", rejects(ex, .mbr, 3 * tb) && !rejects(ex, .gpt, 3 * tb) && !rejects(ex, .mbr, 2 * tb))
        check("FAT32 2 TB felett és 35 MB alatt elutasítva", rejects(fat, .gpt, 3 * tb) && rejects(fat, .mbr, 20_000_000) && !rejects(fat, .mbr, tb))
        let huge = [PartitionSpec(fileSystem: .exfat, name: "A", sizeBytes: .max - 5), PartitionSpec(fileSystem: .exfat, name: "B", sizeBytes: 100)]
        check("a túlcsorduló méretösszeg elutasítva", rejects(huge, .gpt, tb))
        check("ajánlott térkép: 2 TB felett és APFS-hez mindig GPT",
              DiskOps.recommendedScheme(size: 3 * tb, removable: true) == .gpt && DiskOps.recommendedScheme(size: tb, removable: true) == .mbr
              && DiskOps.recommendedScheme(size: tb, removable: true, fileSystem: .apfs) == .gpt)

        // Külső parancs kimenete: a darabhatáron kettévágott ékezetes betű sem vész el.
        let bytes = Data("Árvíztűrő „tükörfúrógép” 🙂".utf8)
        var pending = Data(), text = ""
        for byte in bytes { pending.append(byte); text += Shell.takeText(&pending) }
        check("a kettévágott ékezetes betű megmarad", text == "Árvíztűrő „tükörfúrógép” 🙂" && pending.isEmpty, text)
        let missing = Shell.run("/nincs/ilyen/program", [])
        check("a hiányzó külső program rendezett hibát ad", !missing.ok && missing.status == -1)
    }

    // MARK: - Lemezkép-formátumok

    private static func imageFormats(_ dir: String) throws {
        func file(_ name: String) -> String { (dir as NSString).appendingPathComponent(name) }
        func content(_ seed: UInt64, _ megabytes: Int) -> Data {
            let b = AlignedBuffer(size: megabytes * Int(MiB))
            Pattern.fill(b.ptr, count: b.size, offset: 0, seed: seed)
            return Data(bytes: b.ptr, count: b.size)
        }
        /// Kiírás egy 24 MB-os, üres céleszközre; hiba esetén az üzenetet adja vissza, és hogy a cél érintetlen maradt-e.
        func restore(_ image: String) throws -> (data: Data, error: String?, untouched: Bool) {
            let path = file("formatum-cel.img")
            try Data(count: 24 * Int(MiB)).write(to: URL(fileURLWithPath: path))
            let device = try DeviceAccess.open(target: path, writable: true)
            defer { device.close() }
            do {
                let r = try ImageOps.restore(device: device, from: image, verify: true, control: JobControl(), sink: quiet)
                return (try Data(contentsOf: URL(fileURLWithPath: path)).prefix(Int(r.dataBytes)), r.verified == true ? nil : "eltérés", false)
            } catch {
                return (Data(), "\(error)", !device.didWrite)
            }
        }
        func xz(_ data: Data) -> Data {
            var out = Data(count: data.count + 65536)
            let n = out.withUnsafeMutableBytes { o in
                data.withUnsafeBytes { i in
                    compression_encode_buffer(o.bindMemory(to: UInt8.self).baseAddress!, o.count, i.bindMemory(to: UInt8.self).baseAddress!, i.count, nil, COMPRESSION_LZMA)
                }
            }
            return out.prefix(n)
        }
        let first = content(1, 6), second = content(2, 5)
        try (xz(first) + Data(count: 8) + xz(second)).write(to: URL(fileURLWithPath: file("ket.xz")))
        let two = try restore(file("ket.xz"))
        check("több részből fűzött .xz teljes egészében kiíródik", two.error == nil && two.data == first + second, two.error ?? "\(two.data.count)")
        try xz(first).prefix(3_000_000).write(to: URL(fileURLWithPath: file("csonka.xz")))
        let cut = try restore(file("csonka.xz"))
        check("a csonka .xz hibát jelez", cut.error != nil)

        try Data("Olvass el!\n".utf8).write(to: URL(fileURLWithPath: file("A leírás – olvass el.txt")))
        try first.write(to: URL(fileURLWithPath: file("Képfájl őű.img")))
        try second.write(to: URL(fileURLWithPath: file("masik.img")))
        func zip(_ name: String, _ files: [String]) { _ = Shell.run("/usr/bin/zip", ["-q", "-j", file(name)] + files.map(file), timeout: 60) }
        zip("leirassal.zip", ["A leírás – olvass el.txt", "Képfájl őű.img"])
        let mixed = try restore(file("leirassal.zip"))
        check("zip-ben leírás mellett is csak a lemezkép íródik ki", mixed.error == nil && mixed.data == first, mixed.error ?? "\(mixed.data.count)")
        zip("kettokep.zip", ["Képfájl őű.img", "masik.img"])
        let ambiguous = try restore(file("kettokep.zip"))
        check("több lemezképet tartalmazó zip elutasítva, a lemez érintetlen", ambiguous.error?.contains("több lemezkép") == true && ambiguous.untouched, ambiguous.error ?? "")

        _ = Shell.run("/usr/bin/bsdtar", ["-czf", file("csomag.tar.gz"), "-C", dir, "masik.img"], timeout: 60)
        let tar = try restore(file("csomag.tar.gz"))
        check("a .tar.gz csomag elutasítva, a lemez érintetlen", tar.error?.contains("tar") == true && tar.untouched, tar.error ?? "")
        var udif = Data(count: 4096)
        udif.append(Data("koly".utf8) + Data(count: 508))
        try udif.write(to: URL(fileURLWithPath: file("apple.dmg")))
        let dmg = try restore(file("apple.dmg"))
        check("a tömörített Apple-lemezkép elutasítva, a lemez érintetlen", dmg.error?.contains("hdiutil convert") == true && dmg.untouched, dmg.error ?? "")
        try (Data([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) + Data(count: 4096)).write(to: URL(fileURLWithPath: file("a.7z")))
        let seven = try restore(file("a.7z"))
        check("a .7z archívum elutasítva, a lemez érintetlen", seven.error?.contains("7z") == true && seven.untouched, seven.error ?? "")

        // Megszakított mentés után nem marad csonka képfájl.
        for compress in [false, true] {
            let control = JobControl()
            var cancelled = false
            do {
                _ = try ImageOps.save(device: SimulatedFlash(announced: 512 * MiB, real: 512 * MiB, mode: .genuine), to: file("felbe.img"),
                                      compress: compress, control: control) { event in if case .progress(let p) = event, p.fraction > 0 { control.cancel() } }
            } catch is JobCancelled { cancelled = true }
            check("megszakított mentés (\(compress ? "tömörített" : "nyers")) nem hagy csonka fájlt", cancelled && !FileManager.default.fileExists(atPath: file("felbe.img")))
        }
    }

    private static func sha(_ path: String) -> String {
        let r = Shell.run("/usr/bin/shasum", ["-a", "256", path], timeout: 60)
        return String(r.text.prefix(64))
    }

    private static func images(_ dir: String) throws {
        func file(_ name: String) -> String { (dir as NSString).appendingPathComponent(name) }
        // Forrás: 40 MiB + egy fél megabájtnyi „csonka” vég, mintával és üres részekkel.
        let sourcePath = file("forras.img")
        FileManager.default.createFile(atPath: sourcePath, contents: nil)
        var fh = FileHandle(forWritingAtPath: sourcePath)!
        try fh.truncate(atOffset: 40 * MiB)
        try fh.close()
        let source = try DeviceAccess.open(target: sourcePath, writable: true)
        let buf = AlignedBuffer(size: Int(MiB))
        for i in [0, 3, 4, 17, 39] {
            Pattern.fill(buf.ptr, count: Int(MiB), offset: UInt64(i) * MiB, seed: 31)
            try source.write(at: UInt64(i) * MiB, from: buf.ptr, count: Int(MiB))
        }
        source.flush()
        let original = sha(sourcePath)

        let plain = try ImageOps.save(device: source, to: file("mentes.img"), compress: false, control: JobControl(), sink: quiet)
        check("nyers mentés: a fájl bitre azonos a forrással", plain.sha256 == original && sha(file("mentes.img")) == original, plain.sha256)
        let packed = try ImageOps.save(device: source, to: file("mentes.img.gz"), compress: true, control: JobControl(), sink: quiet)
        check("tömörített mentés: kisebb fájl, azonos ellenőrző összeg", packed.sha256 == original && packed.fileBytes < 30 * MiB && packed.fileBytes > 0)
        source.close()

        func target(_ name: String, megabytes: UInt64) throws -> (BlockDevice, String) {
            let path = file(name)
            FileManager.default.createFile(atPath: path, contents: nil)
            fh = FileHandle(forWritingAtPath: path)!
            try fh.truncate(atOffset: megabytes * MiB)
            try fh.close()
            return (try DeviceAccess.open(target: path, writable: true), path)
        }
        func restores(_ image: String, _ label: String) throws {
            let (device, path) = try target("cel-\(label).img", megabytes: 40)
            let r = try ImageOps.restore(device: device, from: image, verify: true, control: JobControl(), sink: quiet)
            (device as? FDBlockDevice)?.close()
            check("visszaírás (\(label)): ellenőrzés rendben, a cél bitre azonos", r.verified == true && r.sha256 == original && sha(path) == original,
                  "\(r.dataBytes) bájt, \(r.sha256)")
        }
        try restores(file("mentes.img"), "nyers")
        try restores(file("mentes.img.gz"), "gzip")
        if let xz = ["/opt/homebrew/bin/xz", "/usr/local/bin/xz"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            _ = Shell.run(xz, ["-1", "-k", "-T2", "--block-size=4MiB", file("mentes.img")], timeout: 120)
            try restores(file("mentes.img.xz"), "xz, beépített kibontóval")
        }
        _ = Shell.run("/usr/bin/zip", ["-q", "-j", file("mentes.zip"), file("mentes.img")], timeout: 120)
        try restores(file("mentes.zip"), "zip")

        // Kisebb kép nagyobb lemezre: csak a kép hosszáig ír, a maradék érintetlen.
        let (big, bigPath) = try target("nagyobb.img", megabytes: 48)
        Pattern.fill(buf.ptr, count: Int(MiB), offset: 0, seed: 5)
        try big.write(at: 47 * MiB, from: buf.ptr, count: Int(MiB))
        let partial = try ImageOps.restore(device: big, from: file("mentes.img"), verify: true, control: JobControl(), sink: quiet)
        try big.read(at: 47 * MiB, into: buf.ptr, count: Int(MiB))
        let scratch = AlignedBuffer(size: Int(MiB))
        check("kisebb kép nagyobb lemezre: a kép utáni terület érintetlen",
              partial.verified == true && partial.dataBytes == 40 * MiB && Pattern.verify(buf.ptr, count: Int(MiB), offset: 0, seed: 5, scratch: scratch.ptr).allOK)
        (big as? FDBlockDevice)?.close()
        _ = bigPath

        // Nagyobb kép kisebb lemezre: el sem kezdődik.
        let (small, _) = try target("kisebb.img", megabytes: 16)
        var refused = false
        do { _ = try ImageOps.restore(device: small, from: file("mentes.img"), verify: false, control: JobControl(), sink: quiet) } catch { refused = true }
        let untouched = try isUniform(small, byte: 0)
        check("a lemeznél nagyobb nyers kép elutasítva", refused && untouched)
        var overflow = false
        do { _ = try ImageOps.restore(device: small, from: file("mentes.img.gz"), verify: false, control: JobControl(), sink: quiet) } catch { overflow = true }
        check("a lemeznél nagyobb tömörített kép hibát ad", overflow)
        (small as? FDBlockDevice)?.close()

        // Hamis tároló: a visszaolvasásos ellenőrzésnek észre kell vennie.
        let fake = SimulatedFlash(announced: 40 * MiB, real: 16 * MiB, mode: .limbo)
        let bad = try ImageOps.restore(device: fake, from: file("mentes.img"), verify: true, control: JobControl(), sink: quiet)
        check("hamis tárolón a kiírás ellenőrzése eltérést jelez", bad.verified == false)

        // Olvasási hibás forrás: a mentés elkészül, a hibás rész nullákkal pótolva.
        let damaged = SimulatedFlash(announced: 32 * MiB, real: 32 * MiB, mode: .genuine)
        Pattern.fill(buf.ptr, count: Int(MiB), offset: 0, seed: 8)
        for i in 0..<32 { try damaged.write(at: UInt64(i) * MiB, from: buf.ptr, count: Int(MiB)) }
        damaged.errorRanges = [(10 * MiB)..<(10 * MiB + 128 * 1024)]
        let rescued = try ImageOps.save(device: damaged, to: file("mentett-hibas.img"), compress: false, control: JobControl(), sink: quiet)
        check("olvasási hibás lemezről is készül kép, a hiba mérete ismert", rescued.readErrorBytes == 128 * 1024 && rescued.fileBytes == 32 * MiB,
              "\(rescued.readErrorBytes) bájt hibás")

        // Megszakított mentés nem hagy maga után csonka fájlt.
        let control = JobControl()
        var cancelled = false
        do {
            _ = try ImageOps.save(device: SimulatedFlash(announced: 256 * MiB, real: 256 * MiB, mode: .genuine), to: file("megszakitott.img"),
                                  compress: false, control: control) { event in
                if case .progress(let p) = event, p.fraction > 0.2 { control.cancel() }
            }
        } catch is JobCancelled { cancelled = true }
        check("a megszakított mentés csonka fájlja törlődik", cancelled && !FileManager.default.fileExists(atPath: file("megszakitott.img")))
    }

    private static func smart() {
        let nvme: [String: Any] = [
            "model_name": "TESZT SSD", "smart_status": ["passed": true], "temperature": ["current": 38],
            "power_on_time": ["hours": 847], "power_cycle_count": 468,
            "nvme_smart_health_information_log": ["percentage_used": 2, "available_spare": 100, "available_spare_threshold": 99,
                                                  "data_units_written": 1000, "media_errors": 0, "unsafe_shutdowns": 21],
        ]
        let a = Smart.parse(nvme)
        check("NVMe: állapot, hőmérséklet és elhasználtság kiolvasva", a.supported && a.passed == true && a.temperature == 38 && a.wearPercent == 2)
        check("NVMe: a kiírt adatmennyiség átszámítva", a.rows.contains { $0.0 == "Összesen kiírva" && $0.1 == Fmt.bytes(512_000_000) })
        let ata: [String: Any] = [
            "smart_status": ["passed": false],
            "ata_smart_attributes": ["table": [["id": 5, "name": "Reallocated_Sector_Ct", "value": 1, "worst": 1, "thresh": 36, "raw": ["string": "2040"]],
                                              ["id": 194, "name": "Temperature_Celsius", "value": 64, "worst": 45, "thresh": 0, "raw": ["string": "36"]]]],
        ]
        let b = Smart.parse(ata)
        check("ATA: hibás állapot és küszöb alatti jellemző felismerve",
              b.passed == false && b.attributes.count == 2 && b.attributes[0].failing && !b.attributes[1].failing)
        let none = Smart.parse(["smartctl": ["messages": [["string": "Operation not supported by device"]]]])
        check("SMART nélküli eszköz: érthető üzenet, nem hiba", !none.supported && (none.message ?? "").contains("nem ad SMART-adatot"))
    }

    // MARK: - Felület frissítése

    private static func eventBuffer() {
        let queue = DispatchQueue(label: "hu.szotyi.disktools.selftest")
        var batches: [[Int]] = [], fractions: [Double] = []
        let data = EventBuffer(interval: 0.05, queue: queue) { events in
            batches.append(events.compactMap { if case .cell(let i, _) = $0 { return i } else { return nil } })
        }
        let progress = EventBuffer(interval: 0.05, keepsOnlyLast: true, queue: queue) { events in
            fractions += events.compactMap { if case .progress(let p) = $0 { return p.fraction } else { return nil } }
        }
        for i in 0..<2000 {
            data.add(.cell(index: i, state: CellState.ok))
            progress.add(.progress(JobProgress(phase: "", fraction: Double(i) / 1999)))
            if i % 20 == 0 { usleep(1500) }
        }
        usleep(150_000)
        queue.sync {
            check("minden térképesemény sorrendben megérkezik", batches.flatMap { $0 } == Array(0..<2000))
            check("a felület ritkítva, kötegekben frissül", batches.count >= 2 && batches.count <= 20, "2000 esemény, \(batches.count) frissítés")
            check("a folyamatjelző utolsó állása nem vész el", fractions.last == 1 && fractions.count <= 20, "\(fractions.count) frissítés")
        }
    }

    // MARK: - Nyelvek

    private static func languages() {
        check("a rendszer nyelvei közül az első ismert nyelvet választja",
              Language.match(["ja-JP", "de-AT", "hu"]) == "de" && Language.match(["es_419"]) == "es" && Language.match(["hu-HU", "en"]) == "hu")
        check("ismeretlen vagy hiányzó rendszernyelvnél angol", Language.match(["ja-JP", "zh-Hans"]) == "en" && Language.match([]) == "en")
        check("a behelyettesítés sorrendje fordításkor megváltoztatható, a % jel megmarad",
              Language.fill("%2$@ – %1$@", ["a", "b"]) == "b – a" && Language.fill("%@: 5 % (%@ %)", ["x", "y"]) == "x: 5 % (y %)")
        check("a behelyettesített érték %@ jeleit nem értelmezi újra", Language.fill("„%@” → %@", ["100%@", "b"]) == "„100%@” → b")

        guard Bundle.main.bundlePath.hasSuffix(".app") else {
            print("  – a fordítások csak a kész app-csomagban ellenőrizhetők (build/DiskTools.app)")
            return
        }
        defer { Language.use("hu") }
        let translated = Language.all.map(\.code).filter { $0 != "hu" }
        let reference = Set(Language.table("en").keys)
        for code in translated {
            let table = Language.table(code)
            let slots = { (s: String) in s.components(separatedBy: "%@").count - 1 + (1...6).reduce(0) { $0 + s.components(separatedBy: "%\($1)$@").count - 1 } }
            check("\(code): teljes a fordítás", table.count > 500 && Set(table.keys) == reference && table.values.allSatisfy { !$0.isEmpty }, "\(table.count) szöveg")
            check("\(code): a behelyettesítések száma mindenhol egyezik", table.allSatisfy { slots($0.key) == slots($0.value) })
            Language.use(code)
            let name = L("NEVTELEN")
            check("\(code): az alapértelmezett kötetnév FAT32-n is érvényes", name != "NEVTELEN" && name.count <= 11 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }, name)
            check("\(code): számok, mértékegység és dátum a nyelv szerint",
                  Fmt.bytes(15_931_539_456) == (code == "en" ? "15.93 GB" : code == "fr" ? "15,93 Go" : "15,93 GB") && !Fmt.timestamp().isEmpty,
                  "\(Fmt.bytes(15_931_539_456)) · \(Fmt.speed(41_500_000)) · \(Fmt.duration(3725)) · \(Fmt.timestamp())")
        }
    }

    // MARK: - Lemezlista

    private static func inventory() {
        let disks = DiskInventory.scan()
        check("a lemezlista nem üres", !disks.isEmpty)
        check("van belső lemez", disks.contains { $0.isInternal })
        let all = disks.flatMap { [$0] + $0.children + $0.children.flatMap { $0.children } }
        check("a rendszerkötet megtalálható a fában", all.contains { $0.mountPoint == "/" })
        check("a belső lemezen nem engedélyezett adatvesztő művelet", disks.filter { $0.isInternal }.allSatisfy { !$0.allowsDestructive })
        check("a partícióoffszetek kitöltöttek", all.filter { !$0.isWhole }.contains { $0.partitionOffset != nil })
    }
}
