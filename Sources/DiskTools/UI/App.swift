import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Futó művelet közben nem lépünk ki azonnal: megszakítjuk, és csak a takarítás (eredeti adatok visszaírása,
    /// tesztfájlok törlése) után zárunk be. A kilépést addig visszavonjuk, és a művelet végén újra kérjük – a rendszer
    /// „terminateLater” várakozása közben a művelet befejezését jelző hívás bizonyos esetekben nem futna le.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            guard let job = model.job else { return .terminateNow }
            guard model.whenIdle == nil else { return .terminateCancel }
            let alert = NSAlert()
            alert.messageText = L("Folyamatban van egy művelet")
            alert.informativeText = L("„\(job.title)” fut. Kilépéskor megszakad; a program megvárja, amíg biztonságosan leáll (az eredeti adatok visszaírását, a tesztfájlok törlését).")
            alert.addButton(withTitle: L("Megszakítás és kilépés"))
            alert.addButton(withTitle: L("Mégse"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            guard model.job != nil else { return .terminateNow }      // közben magától befejeződött
            model.whenIdle = { notice in
                // Időzítőből, hogy a művelet befejezését jelző hívás előbb véget érjen.
                RunLoop.main.add(Timer(timeInterval: 0.05, repeats: false) { _ in
                    if let notice {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = L("A művelet megszakítva.")
                        alert.informativeText = notice
                        alert.runModal()
                    }
                    NSApp.terminate(nil)
                }, forMode: .common)
            }
            model.cancelJob()
            return .terminateCancel
        }
    }
}

struct DiskToolsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        Window("DiskTools", id: "main") {
            ContentView()
                .id(model.language)          // nyelvváltáskor minden szöveg újrarajzolódik
                .environmentObject(model)
                .onAppear { model.startWatching() }
        }
        .defaultSize(width: 1140, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(L("Lemezlista frissítése")) { model.refresh() }
                    .keyboardShortcut("r")
            }
            CommandGroup(after: .newItem) {
                Divider()
                Button(L("Futó művelet megszakítása")) { model.cancelJob() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(model.job == nil)
            }
            CommandGroup(replacing: .help) {}
        }
        Settings {
            SettingsView().environmentObject(model)
        }
    }
}

/// Diagnosztika: a felület képernyőn kívüli kirajzolása PNG-be (képernyőfelvétel nélkül).
///   --render-preview <mappa> [--select diskN] [--tab overview|capacity|speed] [--demo név] [--mode x]
///                    [--dark] [--size SZxM] [--name fájlnév] [--all]
/// Demók: probe-ok, probe-fake, surface-ok, surface-fake, file-ok, speed, running-probe, running-full, running-speed
@MainActor
enum PreviewRenderer {
    static func run(_ args: [String]) {
        guard let outPath = args.first else {
            print("használat: --render-preview <mappa> [--select diskN] [--tab overview|capacity|speed] [--demo név] [--dark] [--size SZxM] [--name n] [--only] [--settings] [--lang hu|en|de|fr|es]")
            return
        }
        var select: String?, tab = DetailTab.overview, demo: String?, dark = false, name = "preview", all = false, settings = false, only = false
        var mode: String?
        var runKind: String?
        var rows = 1
        var action: String?
        var width = 1140.0, height = 780.0
        var i = 1
        while i < args.count {
            switch args[i] {
            case "--select": i += 1; select = args[i]
            case "--tab": i += 1; tab = DetailTab(rawValue: args[i]) ?? .overview
            case "--demo": i += 1; demo = args[i]
            case "--mode": i += 1; mode = args[i]
            case "--run": i += 1; runKind = args[i]
            case "--rows": i += 1; rows = Int(args[i]) ?? 1
            case "--action": i += 1; action = args[i]
            case "--dark": dark = true
            case "--name": i += 1; name = args[i]
            case "--all": all = true
            case "--settings": settings = true
            case "--only": only = true
            case "--size":
                i += 1
                let p = args[i].split(separator: "x").compactMap { Double($0) }
                if p.count == 2 { width = p[0]; height = p[1] }
            default: break
            }
            i += 1
        }
        let outDir = URL(fileURLWithPath: outPath)
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)

        let model = AppModel.shared
        model.showAllDevices = all
        // --only: csak a belső lemez és a kiválasztott látszik (dokumentációs képekhez).
        model.apply(DiskInventory.scan().filter { !only || $0.isInternal || $0.bsdName == select })
        if let select { model.selection = select }
        model.tab = tab
        if let mode {
            if let m = CapacityMode(rawValue: mode) { model.capacityMode = m }
            if let m = SpeedMode(rawValue: mode) { model.speedMode = m }
        }
        if let demo, let node = model.selectedNode {
            Demo.apply(demo, to: model, whole: model.wholeDisk(of: node))
        }
        if let node = model.selectedNode {
            // Partíciós szerkesztő előkészítése: --rows N sor, --action format|rename|create
            let whole = model.wholeDisk(of: node)
            model.resetLayout(for: whole, force: true)
            for _ in 1..<max(rows, 1) { model.addLayoutRow(diskSize: whole.size) }
            switch action {
            case "format": if let p = whole.children.first { model.actionName = p.volumeName ?? L("Névtelen"); model.partitionAction = .format(p.bsdName) }
            case "rename": if let p = whole.children.first { model.actionName = p.volumeName ?? ""; model.partitionAction = .rename(p.bsdName) }
            case "create": if let gap = whole.layout.first(where: { $0.isFree }) { model.partitionAction = .create(gap.offset) }
            default: break
            }
        }

        let host = NSHostingView(rootView: Group { if settings { SettingsView() } else { ContentView() } }.environmentObject(model))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = app.appearance
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        host.layoutSubtreeIfNeeded()
        func shoot(_ shotName: String) {
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                print("nem sikerült a kirajzolás")
                return
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            let url = outDir.appendingPathComponent("\(shotName).png")
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: url)
                print("mentve: \(url.path)")
            }
        }

        // --run: a kiválasztott lemezen a felület saját útvonalán elindít egy valódi műveletet,
        // félidőben és a végén képet ment. (Csak tesztlemezen használd!)
        if let runKind, let node = model.selectedNode {
            let whole = model.wholeDisk(of: node)
            let volume = model.testableVolumes(of: whole).first
            switch runKind {
            case "probe": model.tab = .capacity; model.capacityMode = .quick; model.startQuickProbe(whole)
            case "full": model.tab = .capacity; model.capacityMode = .full; model.startFullTest(whole)
            case "readscan": model.tab = .capacity; model.capacityMode = .readScan; model.startReadScan(whole)
            case "file": model.tab = .capacity; model.capacityMode = .file; if let volume { model.startFileTest(volume, whole: whole) }
            case "speed-file": model.tab = .speed; model.speedMode = .file; if let volume { model.startSpeedFile(volume, whole: whole) }
            case "speed-raw": model.tab = .speed; model.speedMode = .raw; model.startSpeedRaw(whole)
            case "repartition": model.tab = .partitions; model.startRepartition(whole)
            case "firstaid": model.tab = .tools; model.startFirstAid(node, whole: whole, repair: false)
            case "wipe": model.tab = .tools; model.startWipe(whole)
            case "unmount": model.tab = .partitions; model.startSetMounted(whole, whole: whole, mounted: false)
            case "mount": model.tab = .partitions; model.startSetMounted(whole, whole: whole, mounted: true)
            default: print("ismeretlen művelet: \(runKind)")
            }
            var midTaken = false
            let limit = Date().addingTimeInterval(3600)
            while Date() < limit, model.job != nil {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                if !midTaken, let job = model.job, job.progress.value.fraction > 0.3 {
                    midTaken = true
                    shoot(name + "-mid")
                }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.6))
            if let message = model.alertMessage { print("ÜZENET: \(message)") }
            if let record = model.capacityResults[whole.bsdName] { print("EREDMÉNY: \(CapacitySummary(record.outcome).title)") }
            if let speed = model.speedResults[whole.bsdName] { print(Report.text(speed)) }
            if let report = model.reports[whole.bsdName] { print("JELENTÉS: \(report.text)") }
            if let fresh = DiskInventory.find(whole.bsdName, in: model.disks) ?? DiskInventory.find(whole.bsdName, in: DiskInventory.scan()) {
                model.apply(DiskInventory.scan())
                _ = fresh
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            }
        }
        shoot(name)
    }
}

/// Mintaadatok a felület előnézetéhez (valódi teszt futtatása nélkül).
@MainActor
enum Demo {
    static func apply(_ name: String, to model: AppModel, whole: DiskNode) {
        let size = whole.size
        switch name {
        case "probe-ok":
            model.capacityResults[whole.bsdName] = CapacityRecord(outcome: .probe(probe(size: size, real: size)), date: Date(), targetName: whole.displayName)
        case "probe-fake":
            model.capacityResults[whole.bsdName] = CapacityRecord(outcome: .probe(probe(size: size, real: size / 4)), date: Date(), targetName: whole.displayName)
        case "surface-ok":
            model.capacityMode = .full
            model.capacityResults[whole.bsdName] = CapacityRecord(outcome: .surface(surface(size: size, real: size)), date: Date(), targetName: whole.displayName)
        case "surface-fake":
            model.capacityMode = .full
            model.capacityResults[whole.bsdName] = CapacityRecord(outcome: .surface(surface(size: size, real: size / 2)), date: Date(), targetName: whole.displayName)
        case "file-ok":
            model.capacityMode = .file
            var r = FileFillResult(volumePath: "/Volumes/TESZT")
            r.plannedBytes = size; r.writtenBytes = size; r.okBytes = size; r.fileCount = Int(size / GiB) + 1
            r.writeSpeed = 11.8e6; r.readSpeed = 42e6; r.remounted = true; r.duration = 1830
            r.cells = [UInt8](repeating: CellState.ok, count: SurfaceTest.cellCount)
            r.writeSeries = curve(size: size, base: 12e6, wobble: 3e6)
            r.readSeries = curve(size: size, base: 42e6, wobble: 2e6)
            model.capacityResults[whole.bsdName] = CapacityRecord(outcome: .file(r), date: Date(), targetName: "TESZT")
        case "speed":
            var r = SpeedResult(mode: .raw, target: whole.displayName)
            r.testBytes = 384 * MiB
            r.seqRead = 43.2e6; r.seqWrite = 12.4e6; r.rndRead = 6.1e6; r.rndWrite = 0.9e6
            r.rndReadIOPS = 1490; r.rndWriteIOPS = 220; r.duration = 58
            r.series["seqRead"] = curve(size: size, base: 43e6, wobble: 2e6, count: 24)
            r.series["seqWrite"] = curve(size: size, base: 12e6, wobble: 3e6, count: 8)
            model.speedResults[whole.bsdName] = r
        case "running-probe":
            let job = JobState(kind: .quickProbe, title: "Gyors kapacitás-ellenőrzés", diskBSD: whole.bsdName, diskSize: size)
            job.progress.value = JobProgress(phase: "Visszaolvasás és ellenőrzés", fraction: 0.58, speed: 38e6, eta: 21)
            job.log = ["Gyors ellenőrzés: 135 mintahely, egyenként 1,0 MB."]
            var s = probe(size: size, real: size).samples
            for i in s.indices where i > s.count / 2 { s[i].state = .pending }
            job.samples = s
            model.job = job
        case "running-full":
            model.capacityMode = .full
            let job = JobState(kind: .fullTest, title: "Teljes felületteszt", diskBSD: whole.bsdName, diskSize: size)
            job.progress.value = JobProgress(phase: "Írás (1/2)", fraction: 0.31, speed: 12.3e6, eta: 1440)
            var cells = [UInt8](repeating: CellState.untested, count: SurfaceTest.cellCount)
            for i in 0..<Int(Double(cells.count) * 0.62) { cells[i] = CellState.written }
            job.cells = cells
            job.series["write"] = Array(curve(size: size, base: 12e6, wobble: 3e6).prefix(124))
            model.job = job
        case "running-speed":
            let job = JobState(kind: .speedFile, title: "Sebességteszt (kötet)", diskBSD: whole.bsdName, diskSize: 512 * MiB)
            job.stage = "seqRead"; job.progress.value = JobProgress(phase: L("Szekvenciális olvasás"), fraction: 0.47, speed: 41e6, eta: 30)
            job.partials["seqWrite"] = 12.1e6
            job.series["seqWrite"] = curve(size: 512 * MiB, base: 12e6, wobble: 3e6, count: 60)
            job.series["seqRead"] = Array(curve(size: 512 * MiB, base: 41e6, wobble: 2e6, count: 60).prefix(28))
            model.job = job
        case "report":
            var report = MaintenanceReport(title: "A lemez particionálása elkészült.")
            report.lines = ["Partíciós térkép: GUID partíciós térkép (GPT)", "  disk9s1  BOOT – MS-DOS (FAT32), 268,4 MB", "  disk9s2  Adat – ExFAT, 15,66 GB"]
            model.reports[whole.bsdName] = report
        case "running-maintenance":
            let job = JobState(kind: .maintenance, title: "Biztonságos törlés", diskBSD: whole.bsdName, diskSize: size)
            job.progress.value = JobProgress(phase: "Felülírás véletlen adattal", fraction: 0.42, speed: 13.1e6, eta: 690)
            job.log = ["Kötetek leválasztása…", "Eszköz megnyitása (ha a rendszer jelszót kér, add meg)…", "\(Fmt.bytes(size)) felülírása – véletlen adattal."]
            model.job = job
        case "smart":
            let top = DiskInventory.topLevel(containing: whole.bsdName, in: model.disks) ?? whole
            model.smart[top.bsdName] = Smart.query(top.bsdName)
        default:
            print("ismeretlen demó: \(name)")
        }
    }

    private static func probe(size: UInt64, real: UInt64) -> ProbeResult {
        let plan = CapacityProbe.plan(size: max(size, 64 * MiB), blockSize: 512, randomSeed: 7)!
        let samples = plan.offsets.map { ProbeSample(offset: $0, state: $0 < real ? .ok : .empty) }
        let fake = real < size
        return ProbeResult(announced: size, estimatedReal: real, precision: fake ? MiB : 0, verdict: fake ? .fakeLimbo : .genuine,
                           samples: samples, wrapModulus: nil, bytesWritten: UInt64(samples.count) * MiB * 2, restored: true,
                           restoreFailures: 0, readSpeed: 41e6, writeSpeed: 9.5e6, duration: fake ? 96 : 61, notes: [])
    }

    private static func surface(size: UInt64, real: UInt64) -> SurfaceResult {
        var r = SurfaceResult(announced: size, destructive: true)
        r.okBytes = real
        r.emptyBytes = size - real
        if real < size { r.firstErrorOffset = real }
        r.writeSpeed = 12.1e6
        r.readSpeed = 43.5e6
        r.duration = 1710
        r.cells = (0..<SurfaceTest.cellCount).map { Double($0) / Double(SurfaceTest.cellCount) < Double(real) / Double(size) ? CellState.ok : CellState.bad }
        r.writeSeries = curve(size: size, base: 12e6, wobble: 3e6)
        r.readSeries = curve(size: size, base: 43e6, wobble: 2e6)
        return r
    }

    private static func curve(size: UInt64, base: Double, wobble: Double, count: Int = 200) -> [SpeedSample] {
        var rng = SplitMix(seed: UInt64(base))
        return (0..<count).map { i in
            let noise = Double(rng.next() % 1000) / 1000 - 0.5
            let slow = sin(Double(i) / Double(count) * 9) * wobble * 0.5
            return SpeedSample(x: Double(size) * Double(i) / Double(count), speed: max(base * 0.2, base + slow + noise * wobble))
        }
    }
}
