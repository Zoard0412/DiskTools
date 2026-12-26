import SwiftUI

struct SpeedView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let whole: DiskNode

    private var volumes: [DiskNode] { model.testableVolumes(of: whole) }

    private var selectedVolume: DiskNode? {
        if let id = model.speedVolume, let v = volumes.first(where: { $0.bsdName == id }) { return v }
        if node.mountPoint != nil, let v = volumes.first(where: { $0.bsdName == node.bsdName }) { return v }
        return volumes.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                ChoiceCard(value: .file, symbol: "doc.fill", title: L("Kötet mérése (fájllal)"),
                              lines: [L("Ideiglenes tesztfájlt ír és olvas"), L("Írás és olvasás, szekvenciális és 4K"), L("Jelszó nélkül fut")],
                              enabled: !volumes.isEmpty, selection: $model.speedMode)
                ChoiceCard(value: .raw, symbol: "cpu.fill", title: L("Nyers eszköz mérése"),
                              lines: [L("Közvetlenül a lemezt méri, a teljes hosszában"), L("Fájlrendszer nélkül is működik"), L("Rendszergazdai jelszót kér")],
                              enabled: true, selection: $model.speedMode)
            }
            options
            startRow
            if let job = model.job {
                if job.diskBSD == whole.bsdName, job.kind.isSpeed {
                    JobProgressPanel(job: job) { model.cancelJob() }
                    LiveSpeedView(job: job)
                } else {
                    Text(L("Jelenleg másik művelet fut (\(job.title)). Egyszerre egy teszt futhat."))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
            } else if let result = model.speedResults[whole.bsdName] {
                SpeedResultView(result: result)
            }
        }
    }

    @ViewBuilder
    private var options: some View {
        switch model.speedMode {
        case .file:
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    if volumes.count > 1 {
                        HStack(spacing: 10) {
                            Text(L("Kötet:")).font(.system(size: 12.5))
                            ChipPicker(options: volumes.map { ($0.bsdName, $0.displayName) },
                                       selection: Binding(get: { selectedVolume?.bsdName ?? "" }, set: { model.speedVolume = $0 }))
                        }
                    }
                    HStack(spacing: 10) {
                        Text(L("Tesztméret:")).font(.system(size: 12.5))
                        ChipPicker(options: [(128, "128 " + Fmt.unit("MB")), (512, "512 " + Fmt.unit("MB")), (1024, "1 " + Fmt.unit("GB")), (4096, "4 " + Fmt.unit("GB"))], selection: $model.speedSizeMB)
                    }
                    if let v = selectedVolume {
                        Text(L("„\(v.displayName)” – szabad hely: \(Fmt.bytes(v.freeBytes ?? 0)). Lassú kártyán (10 MB/s körül) az 512 MB-os teszt nagyjából 1–2 perc; a meglévő fájlokhoz nem nyúl."))
                            .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(L("Ezen a lemezen nincs csatolt, írható kötet – válaszd a nyers eszköz mérését."))
                            .font(.system(size: 12)).foregroundStyle(Palette.warn)
                    }
                }
            }
        case .raw:
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L("A lemez 24 pontján mér szekvenciális olvasást (így a sebesség a pozíció függvényében is látszik), majd véletlen 4K olvasást."))
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Toggle(L("Írási sebesség mérése is (adatmegőrző módon)"), isOn: $model.speedRawWithWrite)
                        .font(.system(size: 12.5))
                        .disabled(!whole.allowsDestructive)
                    Text(whole.allowsDestructive
                         ? L("Az írást helyben újraírással méri: kiolvas egy területet, majd ugyanazt az adatot írja vissza, így a tartalom nem változik. Ehhez a lemez köteteit a teszt idejére leválasztja. Mérés közben ne húzd ki a lemezt.")
                         : L("A belső, illetve írásvédett lemezen a nyers írásmérés biztonsági okból nem érhető el – ott a kötet mérését használd."))
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var startRow: some View {
        let enabled = !model.isBusy && (model.speedMode == .raw || selectedVolume != nil)
        return HStack(spacing: 12) {
            Button {
                switch model.speedMode {
                case .file: if let v = selectedVolume { model.startSpeedFile(v, whole: whole) }
                case .raw: model.startSpeedRaw(whole)
                }
            } label: {
                Label(L("Mérés indítása"), systemImage: "play.fill")
            }
            .buttonStyle(PillButtonStyle())
            .disabled(!enabled)
            Text(model.speedMode == .file
                 ? L("Cél: \(selectedVolume.map { L("„\($0.displayName)” kötet") } ?? "–")")
                 : L("Cél: \(whole.displayName) (\(whole.bsdName), \(Fmt.bytes(whole.size)))"))
                .font(.system(size: 11.5)).foregroundStyle(.secondary)
            Spacer()
        }
    }
}

/// Négy mérőcsempe: szekvenciális és véletlen 4K, olvasás és írás.
struct SpeedTiles: View {
    let seqRead: Double?
    let seqWrite: Double?
    let rndRead: Double?
    let rndWrite: Double?
    var rndReadIOPS: Double?
    var rndWriteIOPS: Double?
    var active: String?

    var body: some View {
        HStack(spacing: 10) {
            tile(L("Szekvenciális olvasás"), seqRead, nil, Palette.read, key: "seqRead")
            tile(L("Szekvenciális írás"), seqWrite, nil, Palette.write, key: "seqWrite")
            tile(L("Véletlen 4K olvasás"), rndRead, rndReadIOPS, Palette.read, key: "rndRead")
            tile(L("Véletlen 4K írás"), rndWrite, rndWriteIOPS, Palette.write, key: "rndWrite")
        }
    }

    private func tile(_ title: String, _ value: Double?, _ iops: Double?, _ color: Color, key: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 8, height: 8)
                Text(title).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            Text(value.map { Fmt.speed($0) } ?? (active == key ? L("mérés…") : "–"))
                .font(.system(size: 21, weight: .bold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(value == nil ? Color.secondary : Color.primary)
            Text(iops.map { Fmt.iops($0) } ?? " ").font(.system(size: 11)).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(active == key ? color.opacity(0.8) : Color.primary.opacity(0.08), lineWidth: active == key ? 1.5 : 1))
    }
}

struct LiveSpeedView: View {
    @ObservedObject var job: JobState

    var body: some View {
        SpeedTiles(seqRead: job.partials["seqRead"], seqWrite: job.partials["seqWrite"],
                   rndRead: job.partials["rndRead"], rndWrite: job.partials["rndWrite"], active: job.stage)
        let lines = speedLines(job.series)
        if !lines.isEmpty {
            Card { SpeedChart(lines: lines, xIsGigabytes: job.kind == .speedRaw && job.diskSize >= 2_000_000_000).equatable() }
        }
    }
}

func speedLines(_ series: [String: [SpeedSample]]) -> [SpeedChart.Line] {
    var lines: [SpeedChart.Line] = []
    if let w = series["seqWrite"], w.count > 1 { lines.append(.init(id: "seqWrite", title: L("Írás"), color: Palette.write, samples: w)) }
    if let r = series["seqRead"], r.count > 1 { lines.append(.init(id: "seqRead", title: L("Olvasás"), color: Palette.read, samples: r)) }
    return lines
}

struct SpeedResultView: View {
    let result: SpeedResult

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("Eredmény")).font(.system(size: 15, weight: .bold))
                Text("· \(result.target) · \(result.mode == .file ? L("kötet") : L("nyers eszköz")) · \(Fmt.timestamp(result.date))")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            SpeedTiles(seqRead: result.seqRead, seqWrite: result.seqWrite, rndRead: result.rndRead, rndWrite: result.rndWrite,
                       rndReadIOPS: result.rndReadIOPS, rndWriteIOPS: result.rndWriteIOPS)
            NotesCard(notes: result.notes)
            let lines = speedLines(result.series)
            if !lines.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(result.mode == .raw ? L("Sebesség a lemez különböző pontjain") : L("Sebesség a tesztfájl mentén"))
                            .font(.system(size: 13, weight: .semibold))
                        SpeedChart(lines: lines, xIsGigabytes: result.mode == .raw && (result.series["seqRead"]?.last?.x ?? 0) >= 2e9)
                    }
                }
            }
            if let rating = SpeedRating(result) {
                Card {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("Értékelés")).font(.system(size: 13, weight: .semibold))
                        Text(rating.text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            DetailsText(text: Report.text(result))
        }
    }
}

/// Közérthető besorolás az írási sebesség alapján (SD-kártyák sebességosztályai szerint).
struct SpeedRating {
    let text: String

    init?(_ r: SpeedResult) {
        guard let w = r.seqWrite else { return nil }
        let mb = w / 1e6
        let cls: String
        switch mb {
        case 90...: cls = L("V90 / UHS-II szintű – 8K és nagy bitrátájú 4K videóhoz is elég")
        case 60..<90: cls = L("V60 szintű – 4K videóhoz, sorozatfotózáshoz elég")
        case 30..<60: cls = L("V30 / U3 szintű – 4K videórögzítéshez megfelel")
        case 10..<30: cls = L("Class 10 / U1 szintű – Full HD videóhoz megfelel, 4K-hoz kevés lehet")
        case 4..<10: cls = L("Class 4–6 szintű – fényképekhez, zenéhez elég, videóhoz lassú")
        default: cls = L("nagyon lassú – csak kis fájlok alkalmi tárolására való")
        }
        var s = L("Folyamatos írás: \(Fmt.speed(w)) → \(cls).")
        if let rw = r.rndWriteIOPS, let rr = r.rndReadIOPS {
            if rr >= 1500, rw >= 500 {
                s += L(" A véletlen elérés alapján alkalmazások futtatására is megfelel (A1 szint: 1500 / 500 IOPS).")
            } else {
                s += L(" Véletlen elérésben (\(Fmt.iops(rr)) olvasás, \(Fmt.iops(rw)) írás) nem éri el az alkalmazásfuttatáshoz ajánlott A1 szintet (1500 / 500 IOPS).")
            }
        }
        text = s
    }
}
