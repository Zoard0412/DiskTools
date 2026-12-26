import SwiftUI

/// Egy kapacitásteszt eredményének rövid összefoglalója (ítélet + magyarázat).
struct CapacitySummary {
    let tone: VerdictBanner.Tone
    let title: String
    let subtitle: String

    init(_ outcome: CapacityOutcome) {
        switch outcome {
        case .probe(let r):
            switch r.verdict {
            case .genuine:
                tone = .good
                title = L("Valódi kapacitás: \(Fmt.bytes(r.announced))")
                subtitle = L("Mind a(z) \(r.samples.count) mintahely megőrizte az adatot a lemez teljes hosszában. A gyors ellenőrzés mintavételes; teljes bizonyosságot a teljes felületteszt ad.")
            case .fakeLimbo:
                tone = .bad
                title = L("HAMIS kapacitás – valójában kb. \(Fmt.bytes(r.estimatedReal))")
                subtitle = L("A lemez \(Fmt.bytes(r.announced)) méretűnek mutatja magát, de e fölött a kiírt adat elvész. Ami a valós határ fölé kerül, az nem olvasható vissza.")
            case .fakeWrap:
                tone = .bad
                title = L("HAMIS kapacitás – valójában kb. \(Fmt.bytes(r.estimatedReal))")
                subtitle = L("A lemez \(Fmt.bytes(r.announced)) méretűnek mutatja magát, de a címzése körbefordul: a valós méret feletti írás a lemez elejét írja felül.")
            case .damaged:
                tone = .warn
                title = L("Hibás tároló – \(r.badSamples) hibás mintahely")
                subtitle = L("A hibák szórtan helyezkednek el, nem a lemez végén: ez elhasználódott vagy sérült tárolóra utal. Futtass teljes felülettesztet a pontos képhez.")
            }
        case .surface(let r):
            if !r.destructive {
                if r.readErrorBytes == 0 {
                    tone = .good
                    title = L("A teljes felület olvasható")
                    subtitle = L("\(Fmt.bytes(r.announced)) végigolvasva olvasási hiba nélkül, átlagosan \(Fmt.speed(r.readSpeed)) sebességgel.")
                } else {
                    tone = .bad
                    title = L("Olvasási hibák: \(Fmt.bytes(r.readErrorBytes))")
                    subtitle = L("A lemez egy része nem olvasható. Az első hiba helye: \(r.firstErrorOffset.map { Fmt.bytes($0) } ?? "–").")
                }
            } else if r.isPerfect {
                tone = .good
                title = L("Hibátlan – a teljes \(Fmt.bytes(r.announced)) valódi")
                subtitle = L("A lemez minden bájtja ki lett írva és hibátlanul vissza lett olvasva.")
            } else if r.looksFake {
                tone = .bad
                title = L("HAMIS kapacitás – csak \(Fmt.bytes(r.okBytes)) használható")
                subtitle = L("A(z) \(Fmt.bytes(r.announced)) méretűnek mutatott lemezből \(Fmt.bytes(r.lostBytes)) adat elveszett vagy felülíródott.")
            } else {
                tone = .warn
                title = L("Hibás tároló – \(Fmt.bytes(r.lostBytes)) sérült")
                subtitle = L("A lemez nagy része jó, de vannak hibás területei. Fontos adatot ne tárolj rajta.")
            }
        case .file(let r):
            if r.isPerfect {
                tone = .good
                title = L("Hibátlan – \(Fmt.bytes(r.writtenBytes)) kiírva és visszaolvasva")
                subtitle = L("A kötet szabad helyére írt tesztadat teljes egészében, hibátlanul visszaolvasható.")
            } else if Double(r.lostBytes) > Double(r.writtenBytes) * 0.02, (r.aliasBytes + r.emptyBytes + r.missingBytes) >= r.corruptBytes {
                tone = .bad
                title = L("HAMIS kapacitás gyanúja – csak \(Fmt.bytes(r.okBytes)) olvasható vissza")
                subtitle = L("A kiírt \(Fmt.bytes(r.writtenBytes))-ból \(Fmt.bytes(r.lostBytes)) elveszett. Ez tipikusan hamis (felülcímkézett) tároló jele.")
            } else {
                tone = .warn
                title = L("Hibás tároló – \(Fmt.bytes(r.lostBytes)) sérült")
                subtitle = L("A kiírt adat egy része sérülten jött vissza. Fontos adatot ne tárolj rajta.")
            }
        }
    }
}

struct CapacityView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let whole: DiskNode
    @State private var confirmFull = false

    private var volumes: [DiskNode] { model.testableVolumes(of: whole) }

    private var selectedVolume: DiskNode? {
        if let id = model.fileTestVolume, let v = volumes.first(where: { $0.bsdName == id }) { return v }
        if node.mountPoint != nil, let v = volumes.first(where: { $0.bsdName == node.bsdName }) { return v }
        return volumes.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            modeGrid
            optionsCard
            startRow
            if let job = model.job {
                if job.diskBSD == whole.bsdName, job.kind.isCapacity {
                    JobProgressPanel(job: job) { model.cancelJob() }
                    LiveCapacityView(job: job)
                } else {
                    Text(L("Jelenleg másik művelet fut (\(job.title)). Egyszerre egy teszt futhat."))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            } else if let record = model.capacityResults[whole.bsdName] {
                CapacityResultView(record: record, whole: whole)
            }
        }
        .alert(L("Minden adat törlődik!"), isPresented: $confirmFull) {
            Button(L("Törlés és teszt indítása"), role: .destructive) { model.startFullTest(whole) }
            Button(L("Mégse"), role: .cancel) {}
        } message: {
            Text(L("A(z) „\(whole.displayName)” (\(Fmt.bytes(whole.size)), \(whole.bsdName)) lemez TELJES tartalma – minden partíció és fájl – véglegesen törlődik. Ez nem vonható vissza."))
        }
    }

    // MARK: Módválasztó

    private var modeGrid: some View {
        let rawOK = whole.allowsDestructive
        return VStack(spacing: 10) {
            HStack(spacing: 10) {
                ChoiceCard(value: .quick, symbol: "bolt.fill", title: L("Gyors ellenőrzés"),
                         lines: [L("Kb. 1 perc"), L("Az adatok megmaradnak"), L("Rendszergazdai jelszót kér")],
                         enabled: rawOK, selection: $model.capacityMode)
                ChoiceCard(value: .full, symbol: "square.grid.3x3.fill", title: L("Teljes felületteszt"),
                         lines: [L("A legbiztosabb eredmény"), L("MINDEN ADAT TÖRLŐDIK"), L("Rendszergazdai jelszót kér")],
                         enabled: rawOK, selection: $model.capacityMode)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                ChoiceCard(value: .file, symbol: "doc.on.doc.fill", title: L("Fájlalapú teszt"),
                         lines: [L("A kötet szabad helyét teszteli"), L("A meglévő fájlok megmaradnak"), L("Jelszó nélkül fut")],
                         enabled: !volumes.isEmpty, selection: $model.capacityMode)
                ChoiceCard(value: .readScan, symbol: "eye.fill", title: L("Felületolvasás"),
                         lines: [L("Olvasási hibákat keres"), L("Semmit nem ír a lemezre"), L("Rendszergazdai jelszót kér")],
                         enabled: true, selection: $model.capacityMode)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Beállítások

    @ViewBuilder
    private var optionsCard: some View {
        switch model.capacityMode {
        case .quick:
            Card {
                Text(L("A lemez teljes címtartományában elszórt mintablokkokat ír és olvas vissza, majd visszaállítja az eredeti tartalmat. A hamis (felülcímkézett) kártyákat és pendrive-okat néhány perc alatt kiszűri, és megbecsüli a valós kapacitást. A teszt idejére a lemez kötetei le lesznek választva."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        case .full:
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("A lemez minden bájtját végigírja egyedi mintával, majd mindent visszaolvas és ellenőriz. Közben az írási és olvasási sebességet is méri a teljes felületen. Egy 16 GB-os kártyánál ez nagyjából 20–40 perc."))
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Toggle(L("A teszt végén formázza újra a lemezt (hogy azonnal használható legyen)"), isOn: $model.formatAfterFullTest)
                        .font(.system(size: 12.5))
                    if model.formatAfterFullTest {
                        HStack(spacing: 10) {
                            Text(L("Formátum:")).font(.system(size: 12.5))
                            ChipPicker(options: [(.exfat, "ExFAT"), (.fat32, "FAT32"), (.apfs, "APFS"), (.hfs, "Mac OS Extended")], selection: $model.formatFileSystem)
                            Text(L("Név:")).font(.system(size: 12.5)).padding(.leading, 8)
                            TextField(L("Névtelen"), text: $model.formatName).textFieldStyle(.roundedBorder).frame(width: 150)
                        }
                        Text(model.formatFileSystem.hint).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
        case .file:
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("Tesztfájlokkal tölti fel a kötet szabad helyét, majd mindent visszaolvas és ellenőriz – a meglévő fájlokhoz nem nyúl. A teljes kapacitás vizsgálatához üres (frissen formázott) köteten futtasd."))
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if volumes.count > 1 {
                        HStack(spacing: 10) {
                            Text(L("Kötet:")).font(.system(size: 12.5))
                            ChipPicker(options: volumes.map { ($0.bsdName, $0.displayName) },
                                       selection: Binding(get: { selectedVolume?.bsdName ?? "" }, set: { model.fileTestVolume = $0 }))
                        }
                    }
                    if let v = selectedVolume {
                        HStack(spacing: 10) {
                            Text(L("Mennyiség:")).font(.system(size: 12.5))
                            ChipPicker(options: amountOptions(for: v), selection: $model.fileTestLimitGB)
                        }
                        Text(L("„\(v.displayName)” – szabad hely: \(Fmt.bytes(v.freeBytes ?? 0))\(whole.isInternal ? L(". A belső lemezen legfeljebb a szabad hely fele használható a teszthez.") : "")"))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    } else {
                        Text(L("Ezen a lemezen nincs csatolt, írható kötet. Formázd meg a lemezt, vagy válassz másik tesztmódot."))
                            .font(.system(size: 12)).foregroundStyle(Palette.warn)
                    }
                }
            }
        case .readScan:
            Card {
                Text(L("Végigolvassa a teljes lemezt, és jelzi az olvashatatlan területeket. Semmit nem ír, így bármilyen lemezen biztonságos – a kapacitás valódiságát viszont nem tudja megállapítani, csak a hibás szektorokat és az olvasási sebességet."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func amountOptions(for volume: DiskNode) -> [(value: Int, label: String)] {
        let freeGB = Double(volume.freeBytes ?? 0) / 1e9
        var out: [(value: Int, label: String)] = [(0, whole.isInternal ? L("A szabad hely fele") : L("Teljes szabad hely"))]
        for gb in [1, 4, 16, 64] where Double(gb) < freeGB { out.append((gb, "\(gb) GB")) }
        return out
    }

    // MARK: Indítás

    private var startRow: some View {
        let mode = model.capacityMode
        let rawOK = whole.allowsDestructive
        let enabled: Bool = {
            guard !model.isBusy else { return false }
            switch mode {
            case .quick, .full: return rawOK
            case .file: return selectedVolume != nil
            case .readScan: return true
            }
        }()
        return HStack(spacing: 12) {
            Button {
                switch mode {
                case .quick: model.startQuickProbe(whole)
                case .full: confirmFull = true
                case .file: if let v = selectedVolume { model.startFileTest(v, whole: whole) }
                case .readScan: model.startReadScan(whole)
                }
            } label: {
                Label(mode == .full ? L("Teljes teszt indítása…") : L("Teszt indítása"), systemImage: "play.fill")
            }
            .buttonStyle(PillButtonStyle(kind: mode == .full ? .destructive : .primary))
            .disabled(!enabled)
            if !rawOK, mode == .quick || mode == .full {
                Text(whole.isInternal ? L("A belső lemezen biztonsági okból nem futtatható írással járó nyers teszt – használd a fájlalapú tesztet.")
                                      : L("Ez a lemez írásvédett, ezért csak olvasó teszt futtatható rajta."))
                    .font(.system(size: 11.5)).foregroundStyle(Palette.warn)
            } else {
                Text(L("Céllemez: \(whole.displayName) (\(whole.bsdName), \(Fmt.bytes(whole.size)))"))
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

/// Élő megjelenítés teszt közben.
struct LiveCapacityView: View {
    @ObservedObject var job: JobState

    var body: some View {
        if job.kind == .quickProbe {
            if !job.samples.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Mintahelyek a lemezen")).font(.system(size: 13, weight: .semibold))
                        SampleStrip(samples: job.samples, size: job.diskSize)
                        SampleLegend()
                    }
                }
            }
        } else {
            if !job.cells.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Felületi térkép")).font(.system(size: 13, weight: .semibold))
                        SurfaceMap(cells: job.cells).equatable()
                        SurfaceLegend()
                    }
                }
            }
            let lines = chartLines(write: job.series["write"] ?? [], read: job.series["read"] ?? [])
            if !lines.isEmpty {
                Card {
                    SpeedChart(lines: lines, xIsGigabytes: job.diskSize >= 2_000_000_000).equatable()
                }
            }
        }
    }
}

func chartLines(write: [SpeedSample], read: [SpeedSample]) -> [SpeedChart.Line] {
    var lines: [SpeedChart.Line] = []
    if write.count > 1 { lines.append(.init(id: "write", title: L("Írás"), color: Palette.write, samples: write)) }
    if read.count > 1 { lines.append(.init(id: "read", title: L("Olvasás"), color: Palette.read, samples: read)) }
    return lines
}

struct SampleLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            LegendDot(color: Palette.ok, text: L("megőrizte az adatot"))
            LegendDot(color: Palette.bad, text: L("elveszett / idegen adat"))
            LegendDot(color: Palette.warn, text: L("I/O hiba"))
            LegendDot(color: Color.gray.opacity(0.45), text: L("még nem vizsgált"))
        }
    }
}

struct SurfaceLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            LegendDot(color: Palette.ok, text: L("hibátlan"))
            LegendDot(color: Palette.written, text: L("kiírva"))
            LegendDot(color: Palette.bad, text: L("hibás adat"))
            LegendDot(color: Palette.warn, text: L("I/O hiba"))
            LegendDot(color: Palette.idle, text: L("nem vizsgált"))
        }
    }
}

/// Egy befejezett kapacitásteszt eredménye.
struct CapacityResultView: View {
    @EnvironmentObject var model: AppModel
    let record: CapacityRecord
    var whole: DiskNode?

    /// Hamis kapacitás esetén a megbízhatóan használható méret.
    private var fakeRealBytes: UInt64? {
        switch record.outcome {
        case .probe(let r): return r.isFake ? r.estimatedReal : nil
        case .surface(let r):
            guard r.looksFake else { return nil }
            // Körbeforduló címzésnél a lemez eleje íródik felül, ezért ott a jó adat mennyisége a mérvadó.
            return r.aliasBytes > r.emptyBytes ? r.okBytes : (r.firstErrorOffset ?? r.okBytes)
        case .file: return nil
        }
    }

    private var notes: [String] {
        switch record.outcome {
        case .probe(let r): return r.notes
        case .surface(let r): return r.notes
        case .file(let r): return r.notes
        }
    }

    var body: some View {
        let summary = CapacitySummary(record.outcome)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("Eredmény")).font(.system(size: 15, weight: .bold))
                Text("· \(record.targetName) · \(Fmt.timestamp(record.date))").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            VerdictBanner(tone: summary.tone, title: summary.title, subtitle: summary.subtitle)
            NotesCard(notes: notes)
            if let real = fakeRealBytes, let whole, whole.allowsDestructive, real >= 80 * MiB {
                Card {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L("Használhatóvá tehető a valós méretén")).font(.system(size: 13, weight: .semibold))
                            Text(L("A lemezt úgy particionáljuk, hogy csak a ténylegesen létező kb. \(Fmt.bytes(UInt64(Double(real) * 0.97))) legyen lefoglalva – a hamis területre így nem kerülhet adat. Minden meglévő adat törlődik. Az ilyen tároló ettől még megbízhatatlan marad."))
                                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button(L("Particionálás a valós méretre…")) {
                            model.confirm = PendingConfirm(
                                title: L("Minden adat törlődik!"),
                                message: L("A(z) „\(whole.displayName)” (\(whole.bsdName)) lemez teljes tartalma törlődik, és egyetlen, a valós kapacitásnak megfelelő partíció jön létre rajta. Ez nem vonható vissza."),
                                button: L("Törlés és particionálás")) { model.startFixFake(whole, realBytes: real) }
                        }
                        .buttonStyle(PillButtonStyle(kind: .destructive))
                        .disabled(model.isBusy)
                    }
                }
            }
            switch record.outcome {
            case .probe(let r):
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Mintahelyek a lemezen")).font(.system(size: 13, weight: .semibold))
                        SampleStrip(samples: r.samples, size: r.announced, realCapacity: r.isFake ? r.estimatedReal : nil)
                        SampleLegend()
                    }
                }
                StatRow(items: [
                    (L("Kijelzett méret"), Fmt.bytes(r.announced)),
                    (L("Valós (becsült)"), Fmt.bytes(r.estimatedReal)),
                    (L("Hibás minták"), "\(r.badSamples) / \(r.samples.count)"),
                    (L("Időtartam"), Fmt.duration(r.duration)),
                ])
                DetailsText(text: Report.text(r))
            case .surface(let r):
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("Felületi térkép")).font(.system(size: 13, weight: .semibold))
                        SurfaceMap(cells: r.cells)
                        SurfaceLegend()
                    }
                }
                StatRow(items: [
                    (L("Hibátlan"), Fmt.bytes(r.okBytes)),
                    (L("Elveszett / hibás"), Fmt.bytes(r.lostBytes)),
                    (L("Írás"), r.writeSpeed > 0 ? Fmt.speed(r.writeSpeed) : "–"),
                    (L("Olvasás"), Fmt.speed(r.readSpeed)),
                ])
                let lines = chartLines(write: r.writeSeries, read: r.readSeries)
                if !lines.isEmpty {
                    Card { SpeedChart(lines: lines, xIsGigabytes: r.announced >= 2_000_000_000) }
                }
                DetailsText(text: Report.text(r))
            case .file(let r):
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("A kiírt adat térképe")).font(.system(size: 13, weight: .semibold))
                        SurfaceMap(cells: r.cells)
                        SurfaceLegend()
                    }
                }
                StatRow(items: [
                    (L("Kiírva"), Fmt.bytes(r.writtenBytes)),
                    (L("Hibátlan"), Fmt.bytes(r.okBytes)),
                    (L("Írás"), Fmt.speed(r.writeSpeed)),
                    (L("Olvasás"), Fmt.speed(r.readSpeed)),
                ])
                let lines = chartLines(write: r.writeSeries, read: r.readSeries)
                if !lines.isEmpty {
                    Card { SpeedChart(lines: lines, xIsGigabytes: r.plannedBytes >= 2_000_000_000) }
                }
                DetailsText(text: Report.text(r))
            }
        }
    }
}

/// A művelet közben történt, fontos megjegyzések (ha vannak).
struct NotesCard: View {
    let notes: [String]

    var body: some View {
        if !notes.isEmpty {
            Card {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                        Label(note, systemImage: "exclamationmark.circle")
                            .font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// Kiemelt számok egy sorban.
struct StatRow: View {
    let items: [(String, String)]

    var body: some View {
        HStack(spacing: 10) {
            ForEach(items.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 3) {
                    Text(items[i].0).font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(items[i].1).font(.system(size: 17, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                }
                .padding(11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.045)))
            }
        }
    }
}
