import Foundation
import SwiftUI

enum DetailTab: String, CaseIterable, Identifiable {
    case overview, capacity, speed, partitions, tools
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return L("Áttekintés")
        case .capacity: return L("Kapacitásteszt")
        case .speed: return L("Sebességteszt")
        case .partitions: return L("Partíciók")
        case .tools: return L("Eszközök")
        }
    }
    var symbol: String {
        switch self {
        case .overview: return "info.circle"
        case .capacity: return "checkmark.shield"
        case .speed: return "speedometer"
        case .partitions: return "square.split.2x1"
        case .tools: return "wrench.and.screwdriver"
        }
    }
}

enum CapacityMode: String, CaseIterable, Identifiable {
    case quick, full, file, readScan
    var id: String { rawValue }
}

enum SpeedMode: String, CaseIterable, Identifiable {
    case file, raw
    var id: String { rawValue }
}

enum CapacityOutcome {
    case probe(ProbeResult)
    case surface(SurfaceResult)
    case file(FileFillResult)
}

struct CapacityRecord {
    let outcome: CapacityOutcome
    let date: Date
    let targetName: String
}

enum JobKind {
    case quickProbe, fullTest, fileTest, readScan, speedFile, speedRaw, maintenance

    var isCapacity: Bool {
        switch self {
        case .quickProbe, .fullTest, .fileTest, .readScan: return true
        default: return false
        }
    }

    var isSpeed: Bool { self == .speedFile || self == .speedRaw }
}

/// Az új partíciós elrendezés egy sora a szerkesztőben.
struct LayoutRow: Identifiable, Equatable {
    var id = UUID()
    var fileSystem: FileSystemChoice? = .exfat   // nil = szabadon hagyott terület
    var name = L("Névtelen")
    var sizeText = ""                            // GB-ban; üres = a fennmaradó hely

    /// A megadott méret bájtban (nil = maradék, vagy értelmezhetetlen szöveg).
    var sizeBytes: UInt64? { LayoutRow.bytes(fromGB: sizeText) }

    /// GB-ban beírt szám bájtban. (A felső határ nélkül egy elgépelt, túl nagy szám összeomlást okozna.)
    static func bytes(fromGB text: String) -> UInt64? {
        let t = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        guard let gb = Double(t), gb > 0, gb < 1_000_000_000 else { return nil }
        return UInt64(gb * 1_000_000_000)
    }
    var sizeIsValid: Bool {
        let t = sizeText.trimmingCharacters(in: .whitespaces)
        return t.isEmpty || sizeBytes != nil
    }
}

/// A partíciós táblázat soraihoz tartozó, éppen szerkesztett művelet.
enum PartitionAction: Equatable {
    case format(String)       // a partíció BSD neve
    case rename(String)
    case create(UInt64)       // a szabad terület kezdete
}

/// Megerősítést igénylő (adatvesztéssel járó) művelet.
struct PendingConfirm: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let button: String
    let action: () -> Void
}

/// A folyamatjelző pillanatnyi állása.
final class ProgressState: ObservableObject {
    @Published var value = JobProgress(phase: L("Előkészítés…"), fraction: 0)
}

/// Egy futó művelet élő állapota (a felület ezt figyeli).
@MainActor
final class JobState: ObservableObject {
    let kind: JobKind
    let title: String
    let diskBSD: String
    let diskSize: UInt64
    let control = JobControl()
    let started = Date()

    /// A sűrűn változó folyamatjelző külön objektum: így a térkép és a grafikonok nem rajzolódnak újra vele.
    let progress = ProgressState()
    @Published var log: [String] = []
    @Published var samples: [ProbeSample] = []
    @Published var cells: [UInt8] = []
    @Published var series: [String: [SpeedSample]] = [:]
    @Published var partials: [String: Double] = [:]
    @Published var stage: String?
    @Published var cancelling = false

    init(kind: JobKind, title: String, diskBSD: String, diskSize: UInt64) {
        self.kind = kind
        self.title = title
        self.diskBSD = diskBSD
        self.diskSize = diskSize
    }

    /// Egy köteg esemény feldolgozása: a nagyobb adatok kötegenként csak egyszer változnak, így csak egyszer rajzolódnak ki.
    func apply(_ events: [JobEvent]) {
        var newCells = cells, newSeries = series
        var cellsChanged = false, seriesChanged = false
        for event in events {
            switch event {
            case .progress(let p):
                progress.value = p
            case .log(let s):
                log.append(s)
            case .probeSamples(let s):
                samples = s
            case .speedSample(let name, let sample):
                newSeries[name, default: []].append(sample)
                seriesChanged = true
            case .cell(let index, let state):
                if newCells.isEmpty { newCells = [UInt8](repeating: CellState.untested, count: SurfaceTest.cellCount) }
                if index < newCells.count { newCells[index] = state }
                cellsChanged = true
            case .partial(let key, let value):
                partials[key] = value
            case .stage(let key):
                stage = key
            }
        }
        if cellsChanged { cells = newCells }
        if seriesChanged { series = newSeries }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var disks: [DiskNode] = []
    @Published var selection: String?
    @Published var tab: DetailTab = .overview
    @Published var showAllDevices = false
    @Published var job: JobState?
    @Published var alertMessage: String?
    /// A választott nyelv; üres = a rendszeré.
    @Published var language = Language.chosen { didSet { Language.choose(language) } }

    // Eredmények a teljes lemez BSD neve szerint
    @Published var capacityResults: [String: CapacityRecord] = [:]
    @Published var speedResults: [String: SpeedResult] = [:]

    // Kapacitásteszt beállításai
    @Published var capacityMode: CapacityMode = .quick
    @Published var formatAfterFullTest = true
    @Published var formatFileSystem: FileSystemChoice = .exfat
    @Published var formatName = L("Névtelen")
    @Published var fileTestLimitGB: Int = 0          // 0 = a teljes szabad hely
    @Published var fileTestVolume: String?

    // Sebességteszt beállításai
    @Published var speedMode: SpeedMode = .file
    @Published var speedSizeMB = 512
    @Published var speedRawWithWrite = false
    @Published var speedVolume: String?

    // Partíciók és eszközök
    @Published var reports: [String: MaintenanceReport] = [:]
    @Published var smart: [String: SmartInfo] = [:]
    @Published var smartLoading: String?
    @Published var partitionAction: PartitionAction?
    @Published var actionFileSystem: FileSystemChoice = .exfat
    @Published var actionName = L("Névtelen")
    @Published var actionSizeText = ""
    @Published var layoutScheme: PartitionScheme = .mbr
    @Published var layoutRows: [LayoutRow] = [LayoutRow()]
    @Published var layoutDisk: String?
    @Published var wipeRandom = false
    @Published var wipeFormatAfter = true
    @Published var imageCompress = true
    @Published var imageVerify = true
    @Published var confirm: PendingConfirm?

    /// Kilépés művelet közben: egyszer lefut, amint a művelet leállt. Megkapja a megszakítás fontos üzenetét, ha van ilyen
    /// (pl. hogy az eredeti adat nem állt vissza) – ilyenkor az ablakban már nem jelenik meg üzenet, mert az a kilépést is megakasztaná.
    var whenIdle: ((_ notice: String?) -> Void)?

    private var activity: NSObjectProtocol?
    private var refreshPending = false
    private let watcher = DiskWatcher()
    private var identities: [String: String] = [:]
    /// A lekérdezések egymás után futnak, hogy egy korábbi (lassabb) eredmény ne írja felül a frissebbet.
    private let scanQueue = DispatchQueue(label: "hu.szotyi.disktools.scan", qos: .userInitiated)

    // MARK: - Lemezlista

    private var watching = false

    func startWatching() {
        guard !watching else { return }
        watching = true
        watcher.start()
        NotificationCenter.default.addObserver(forName: DiskWatcher.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        refresh()
    }

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.refreshPending = false
            self?.refresh()
        }
    }

    func refresh() {
        scanQueue.async {
            let scanned = DiskInventory.scan()
            DispatchQueue.main.async { self.apply(scanned) }
        }
    }

    func apply(_ scanned: [DiskNode]) {
        if disks != scanned { disks = scanned }      // változás nélkül nem rajzoljuk újra a felületet
        // Ha egy azonosító alatt már másik lemez van, a régi eredmények nem érvényesek.
        var current: [String: String] = [:]
        for d in scanned { current[d.bsdName] = "\(d.mediaName)|\(d.size)" }
        for (bsd, identity) in identities where current[bsd] != identity {
            capacityResults.removeValue(forKey: bsd)
            speedResults.removeValue(forKey: bsd)
            reports.removeValue(forKey: bsd)
            smart.removeValue(forKey: bsd)
        }
        identities = current
        if let sel = selection, DiskInventory.find(sel, in: scanned) == nil { selection = nil }
        if selection == nil {
            selection = (visibleDisks.first { !$0.isInternal && !$0.isDiskImage } ?? visibleDisks.first)?.bsdName
        }
    }

    /// A megjelenítendő lemezek: alapból a rendszer saját lemezképei (szimulátorok, kriptexek) rejtve maradnak.
    var visibleDisks: [DiskNode] {
        if showAllDevices { return disks }
        return disks.filter { d in
            guard d.isDiskImage else { return true }
            let mounts = d.mountedVolumes.compactMap { $0.mountPoint }
            if mounts.isEmpty { return true }
            return !mounts.allSatisfy { AppModel.isSystemMount($0) }
        }
    }

    static func isSystemMount(_ path: String) -> Bool {
        path.hasPrefix("/Library/Developer/") || path.hasPrefix("/private/var/run/") || path.hasPrefix("/System/Library/")
            || path.hasPrefix("/private/var/db/")
    }

    /// Egy lemez megjelenítendő gyermekei (a belső lemez rendszerkötetei alapból rejtve).
    func visibleChildren(of node: DiskNode) -> [DiskNode] {
        if showAllDevices { return node.children }
        return node.children.filter { c in
            if c.content == "69646961-6700-11AA-AA11-00306543ECAC" || c.content == "52637672-7900-11AA-AA11-00306543ECAC" { return false }
            if let m = c.mountPoint {
                if m == "/" || m == "/System/Volumes/Data" { return true }
                if m.hasPrefix("/System/Volumes/") || AppModel.isSystemMount(m) { return false }
                return true
            }
            if node.isInternal, c.volumeKind == "apfs", ["Recovery", "Update", "Preboot", "VM"].contains(c.volumeName ?? "") { return false }
            return true
        }
    }

    var selectedNode: DiskNode? {
        guard let selection else { return nil }
        return DiskInventory.find(selection, in: disks)
    }

    func wholeDisk(of node: DiskNode) -> DiskNode {
        DiskInventory.topLevel(containing: node.bsdName, in: disks) ?? node
    }

    /// Fájlalapú műveletekhez használható kötetek a lemezen.
    func testableVolumes(of whole: DiskNode) -> [DiskNode] {
        whole.mountedVolumes.filter { v in
            guard let m = v.mountPoint else { return false }
            if m == "/" { return false }                       // a rendszerkötet csak olvasható; a Data kötet képviseli
            if m == "/System/Volumes/Data" { return true }
            return !m.hasPrefix("/System/Volumes/") && !AppModel.isSystemMount(m)
        }
    }

    /// A kötethez tartozó írható tesztmappa (a belső lemezen a felhasználó gyorsítótár-mappája).
    static func testDirectory(for volume: DiskNode) -> String? {
        guard let m = volume.mountPoint else { return nil }
        if m == "/" || m == "/System/Volumes/Data" {
            let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("hu.szotyi.disktools")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir.path
        }
        return m
    }

    // MARK: - Műveletek indítása

    var isBusy: Bool { job != nil }

    private func begin(_ state: JobState) {
        job = state
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                         reason: "DiskTools lemezteszt")
    }

    private func end(notice: String? = nil) {
        job = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        if let action = whenIdle {
            whenIdle = nil
            action(notice)
            return
        }
        refresh()
    }

    /// A háttérszál eseményeit ritkítva továbbítja a főszálra: a folyamatjelzőt másodpercenként legfeljebb 5-ször,
    /// a térképet és a görbéket (amelyek kirajzolása jóval drágább) legfeljebb kétszer.
    private func makeSink(for state: JobState) -> JobSink {
        let progress = EventBuffer(interval: 0.2, keepsOnlyLast: true) { state.apply($0) }
        let data = EventBuffer(interval: 0.5) { state.apply($0) }
        return { event in
            if case .progress = event { progress.add(event) } else { data.add(event) }
        }
    }

    private func run<T>(_ state: JobState, work: @escaping (JobControl, @escaping JobSink) throws -> T,
                        completion: @escaping (T) -> Void) {
        guard job == nil else { return }
        begin(state)
        let sink = makeSink(for: state)
        let control = state.control
        Thread.detachNewThread {
            Thread.current.qualityOfService = .userInitiated
            let outcome: Result<T, Error>
            do {
                outcome = .success(try work(control, sink))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                switch outcome {
                case .success(let value):
                    completion(value)
                case .failure(let error):
                    let cancelled = error as? JobCancelled
                    if self.whenIdle != nil {
                        self.end(notice: cancelled == nil ? "\(error)" : cancelled?.note)
                        return
                    }
                    self.alertMessage = cancelled.map { [L("A művelet megszakítva."), $0.note].compactMap { $0 }.joined(separator: "\n\n") } ?? "\(error)"
                }
                self.end()
            }
        }
    }

    func cancelJob() {
        guard let job else { return }
        job.cancelling = true
        job.control.cancel()
    }

    func startQuickProbe(_ whole: DiskNode) {
        let state = JobState(kind: .quickProbe, title: L("Gyors kapacitás-ellenőrzés"), diskBSD: whole.bsdName, diskSize: whole.size)
        run(state, work: { control, sink in
            try Operations.quickProbe(disk: whole, control: control, sink: sink)
        }, completion: { result in
            self.capacityResults[whole.bsdName] = CapacityRecord(outcome: .probe(result), date: Date(), targetName: whole.displayName)
        })
    }

    func startFullTest(_ whole: DiskNode) {
        let plan = formatAfterFullTest ? Operations.FormatPlan(fileSystem: formatFileSystem, name: formatName) : nil
        let state = JobState(kind: .fullTest, title: L("Teljes felületteszt"), diskBSD: whole.bsdName, diskSize: whole.size)
        run(state, work: { control, sink in
            try Operations.fullTest(disk: whole, formatAfter: plan, control: control, sink: sink)
        }, completion: { result in
            self.capacityResults[whole.bsdName] = CapacityRecord(outcome: .surface(result), date: Date(), targetName: whole.displayName)
        })
    }

    func startReadScan(_ whole: DiskNode) {
        let state = JobState(kind: .readScan, title: L("Felületolvasás"), diskBSD: whole.bsdName, diskSize: whole.size)
        run(state, work: { control, sink in
            try Operations.readScan(disk: whole, control: control, sink: sink)
        }, completion: { result in
            self.capacityResults[whole.bsdName] = CapacityRecord(outcome: .surface(result), date: Date(), targetName: whole.displayName)
        })
    }

    func startFileTest(_ volume: DiskNode, whole: DiskNode) {
        guard let dir = AppModel.testDirectory(for: volume) else { return }
        var limit: UInt64? = fileTestLimitGB > 0 ? UInt64(fileTestLimitGB) * 1_000_000_000 : nil
        if whole.isInternal {
            // A belső lemezt soha nem töltjük tele: legfeljebb a szabad hely fele.
            let cap = (volume.freeBytes ?? 0) / 2
            limit = min(limit ?? cap, cap)
        }
        let direct = dir == volume.mountPoint
        let state = JobState(kind: .fileTest, title: L("Fájlalapú kapacitásteszt"), diskBSD: whole.bsdName, diskSize: volume.freeBytes ?? volume.size)
        run(state, work: { control, sink in
            if direct {
                return try Operations.fileTest(volume: volume, limitBytes: limit, control: control, sink: sink)
            }
            return try FileFillTest.run(volumePath: dir, bsdName: nil, limitBytes: limit, remount: false, control: control, sink: sink)
        }, completion: { result in
            self.capacityResults[whole.bsdName] = CapacityRecord(outcome: .file(result), date: Date(), targetName: volume.displayName)
        })
    }

    func startSpeedFile(_ volume: DiskNode, whole: DiskNode) {
        guard let dir = AppModel.testDirectory(for: volume) else { return }
        let size = UInt64(speedSizeMB) * MiB
        let direct = dir == volume.mountPoint
        let state = JobState(kind: .speedFile, title: L("Sebességteszt (kötet)"), diskBSD: whole.bsdName, diskSize: size)
        run(state, work: { control, sink in
            if direct {
                return try Operations.speedFile(volume: volume, sizeBytes: size, control: control, sink: sink)
            }
            return try SpeedTest.runFile(volumePath: dir, sizeBytes: size, control: control, sink: sink)
        }, completion: { (result: SpeedResult) in
            var r = result
            r.target = volume.displayName
            self.speedResults[whole.bsdName] = r
        })
    }

    func startSpeedRaw(_ whole: DiskNode) {
        let withWrite = speedRawWithWrite && whole.allowsDestructive
        let state = JobState(kind: .speedRaw, title: L("Sebességteszt (nyers eszköz)"), diskBSD: whole.bsdName, diskSize: whole.size)
        run(state, work: { control, sink in
            try Operations.speedRaw(disk: whole, withWrite: withWrite, control: control, sink: sink)
        }, completion: { (result: SpeedResult) in
            var r = result
            r.target = whole.displayName
            self.speedResults[whole.bsdName] = r
        })
    }

    // MARK: - Partíciók és eszközök

    /// Általános karbantartó művelet: haladás + napló, a végén jelentés.
    func startMaintenance(_ title: String, on whole: DiskNode, announce: Bool = false,
                          work: @escaping (JobControl, @escaping JobSink) throws -> MaintenanceReport) {
        let state = JobState(kind: .maintenance, title: title, diskBSD: whole.bsdName, diskSize: whole.size)
        reports.removeValue(forKey: whole.bsdName)
        run(state, work: work, completion: { report in
            self.reports[whole.bsdName] = report
            self.partitionAction = nil
            if announce { self.alertMessage = report.title }
        })
    }

    /// Az elrendezés-szerkesztő alaphelyzete a kiválasztott lemezhez: egyetlen kötet az egész lemezen.
    func resetLayout(for whole: DiskNode, force: Bool = false) {
        guard force || layoutDisk != whole.bsdName else { return }
        layoutDisk = whole.bsdName
        switch whole.content {
        case "GUID_partition_scheme": layoutScheme = .gpt
        case "FDisk_partition_scheme" where whole.size <= DiskOps.mbrLimit: layoutScheme = .mbr
        default: layoutScheme = DiskOps.recommendedScheme(size: whole.size, removable: whole.removable)
        }
        layoutRows = [LayoutRow(fileSystem: DiskOps.recommendedFileSystem(forSize: whole.size), name: L("Névtelen"), sizeText: "")]
    }

    func addLayoutRow(diskSize: UInt64) {
        // A korábbi „maradék” sor megkapja a maradék felét, az új sor lesz a maradék.
        let fixed = layoutRows.compactMap { $0.sizeBytes }.reduce(0, +)
        let remaining = diskSize > fixed ? diskSize - fixed : 0
        for i in layoutRows.indices where layoutRows[i].sizeBytes == nil {
            let half = Double(remaining) / 2 / 1e9
            layoutRows[i].sizeText = Fmt.num(half, half >= 10 ? 0 : 2)
        }
        layoutRows.append(LayoutRow(fileSystem: layoutRows.last?.fileSystem ?? .exfat, name: L("Névtelen \(layoutRows.count + 1)"), sizeText: ""))
    }

    var layoutSpecs: [PartitionSpec] {
        layoutRows.map { PartitionSpec(fileSystem: $0.fileSystem, name: $0.name, sizeBytes: $0.sizeBytes) }
    }

    func startRepartition(_ whole: DiskNode) {
        let scheme = layoutScheme
        let parts = layoutSpecs
        startMaintenance(parts.count == 1 ? L("Lemez törlése és formázása") : L("Lemez particionálása"), on: whole) { control, sink in
            try Operations.repartition(disk: whole, scheme: scheme, parts: parts, control: control, sink: sink)
        }
    }

    func startFormatPartition(_ part: DiskNode, whole: DiskNode) {
        let fs = actionFileSystem, name = actionName
        startMaintenance(L("Partíció formázása"), on: whole) { control, sink in
            try Operations.formatPartition(part, fileSystem: fs, name: name, control: control, sink: sink)
        }
    }

    func startDeletePartition(_ part: DiskNode, whole: DiskNode) {
        startMaintenance(L("Partíció törlése"), on: whole) { control, sink in
            try Operations.deletePartition(part, control: control, sink: sink)
        }
    }

    func startCreatePartition(_ whole: DiskNode, freeOffset: UInt64) {
        let fs = actionFileSystem, name = actionName
        let size = LayoutRow.bytes(fromGB: actionSizeText)
        // Elgépelt méretnél ne induljon el csendben a teljes szabad területtel.
        guard size != nil || actionSizeText.trimmingCharacters(in: .whitespaces).isEmpty else {
            alertMessage = L("A megadott méret („\(actionSizeText)”) nem értelmezhető. Számot adj meg GB-ban (pl. 4 vagy 0,5), vagy hagyd üresen a teljes szabad területhez.")
            return
        }
        startMaintenance(L("Új partíció létrehozása"), on: whole) { control, sink in
            try Operations.createPartition(on: whole, freeOffset: freeOffset, fileSystem: fs, name: name, sizeBytes: size, control: control, sink: sink)
        }
    }

    func startRename(_ volume: DiskNode, whole: DiskNode) {
        let name = actionName
        startMaintenance(L("Kötet átnevezése"), on: whole) { _, sink in
            try Operations.rename(volume, to: name, sink: sink)
        }
    }

    func startSetMounted(_ node: DiskNode, whole: DiskNode, mounted: Bool) {
        startMaintenance(mounted ? L("Csatolás") : L("Leválasztás"), on: whole) { _, sink in
            try Operations.setMounted(node, mounted: mounted, sink: sink)
        }
    }

    func startEject(_ whole: DiskNode) {
        startMaintenance(L("Lemez kiadása"), on: whole, announce: true) { _, sink in
            try Operations.eject(whole, sink: sink)
        }
    }

    func startFirstAid(_ node: DiskNode, whole: DiskNode, repair: Bool) {
        startMaintenance(repair ? L("Elsősegély – javítás") : L("Elsősegély – ellenőrzés"), on: whole) { control, sink in
            try Operations.firstAid(node, repair: repair, control: control, sink: sink)
        }
    }

    func startWipe(_ whole: DiskNode) {
        let random = wipeRandom
        let plan = wipeFormatAfter ? Operations.FormatPlan(fileSystem: formatFileSystem, name: formatName) : nil
        startMaintenance(L("Biztonságos törlés"), on: whole) { control, sink in
            try Operations.wipe(disk: whole, random: random, formatAfter: plan, control: control, sink: sink)
        }
    }

    func startSaveImage(_ whole: DiskNode, to path: String) {
        let compress = imageCompress
        startMaintenance(L("Lemezkép mentése"), on: whole) { control, sink in
            try Operations.saveImage(disk: whole, to: path, compress: compress, control: control, sink: sink)
        }
    }

    func startRestoreImage(_ whole: DiskNode, from path: String) {
        let verify = imageVerify
        startMaintenance(L("Lemezkép kiírása"), on: whole) { control, sink in
            try Operations.restoreImage(disk: whole, from: path, verify: verify, control: control, sink: sink)
        }
    }

    func startFixFake(_ whole: DiskNode, realBytes: UInt64) {
        let fs = DiskOps.recommendedFileSystem(forSize: realBytes)
        tab = .partitions
        startMaintenance(L("Particionálás a valós méretre"), on: whole) { control, sink in
            try Operations.fixFakeCapacity(disk: whole, realBytes: realBytes, fileSystem: fs, name: L("Valódi"), control: control, sink: sink)
        }
    }

    func querySmart(_ whole: DiskNode) {
        guard smartLoading == nil else { return }
        let bsd = whole.bsdName
        smartLoading = bsd
        DispatchQueue.global(qos: .userInitiated).async {
            let info = Smart.query(bsd)
            DispatchQueue.main.async {
                self.smart[bsd] = info
                self.smartLoading = nil
            }
        }
    }
}
