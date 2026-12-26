import SwiftUI
import Charts

enum Palette {
    static let ok = Color(red: 0.20, green: 0.70, blue: 0.36)
    static let bad = Color(red: 0.88, green: 0.24, blue: 0.22)
    static let warn = Color(red: 0.95, green: 0.60, blue: 0.10)
    static let written = Color(red: 0.25, green: 0.52, blue: 0.95)
    static let read = Color(red: 0.20, green: 0.62, blue: 0.86)
    static let write = Color(red: 0.93, green: 0.45, blue: 0.20)
    static let idle = Color.gray.opacity(0.28)
    static let partitions: [Color] = [
        Color(red: 0.25, green: 0.52, blue: 0.95), Color(red: 0.85, green: 0.30, blue: 0.28),
        Color(red: 0.25, green: 0.70, blue: 0.45), Color(red: 0.95, green: 0.65, blue: 0.15),
        Color(red: 0.60, green: 0.40, blue: 0.85), Color(red: 0.20, green: 0.70, blue: 0.75),
        Color(red: 0.90, green: 0.45, blue: 0.65), Color(red: 0.55, green: 0.55, blue: 0.60),
    ]
}

/// Kártyaszerű keret.
struct Card<Content: View>: View {
    var padding: CGFloat = 14
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}

/// Saját rajzolású gomb (a képernyőn kívüli előnézetben is megjelenik).
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, destructive, secondary }
    var kind: Kind = .primary
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = {
            switch kind {
            case .primary: return Color.accentColor
            case .destructive: return Palette.bad
            case .secondary: return Color.primary.opacity(0.10)
            }
        }()
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(kind == .secondary ? Color.primary : Color.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8).fill(fill))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .contentShape(Rectangle())
    }
}

/// Választókártya: ikon, cím és néhány rövid jellemző. Az egymás melletti kártyák egyforma magasak
/// (a sorukra .fixedSize(horizontal: false, vertical: true) kell).
struct ChoiceCard<Value: Hashable>: View {
    let value: Value
    let symbol: String
    let title: String
    let lines: [String]
    let enabled: Bool
    @Binding var selection: Value

    var body: some View {
        let selected = selection == value
        Button {
            selection = value
        } label: {
            HStack(alignment: .top, spacing: 11) {
                Image(systemName: symbol)
                    .font(.system(size: 19))
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13.5, weight: .semibold))
                    ForEach(lines, id: \.self) { line in
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(verbatim: "•")
                            Text(line).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(line == line.uppercased() ? Palette.bad : Color.secondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.6))
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.08), lineWidth: selected ? 1.5 : 1))
            .opacity(enabled ? 1 : 0.5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Választó „chipek" néhány lehetőséghez.
struct ChipPicker<Value: Hashable>: View {
    let options: [(value: Value, label: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 6) {
            ForEach(options.indices, id: \.self) { i in
                let option = options[i]
                let selected = option.value == selection
                Button {
                    selection = option.value
                } label: {
                    Text(option.label)
                        .font(.system(size: 12, weight: selected ? .semibold : .regular))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.accentColor : Color.primary.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Egyszerű folyamatjelző sáv.
struct BarProgress: View {
    var fraction: Double
    var color: Color = .accentColor
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.10))
                Capsule().fill(color).frame(width: max(height, geo.size.width * CGFloat(max(0, min(1, fraction)))))
            }
        }
        .frame(height: height)
    }
}

/// Címke–érték sorok kétoszlopos rácsban (mint a Lemezkezelő alsó táblázata).
struct InfoGrid: View {
    let rows: [(String, String)]

    var body: some View {
        let half = (rows.count + 1) / 2
        HStack(alignment: .top, spacing: 18) {
            column(Array(rows.prefix(half)))
            column(Array(rows.dropFirst(half)))
        }
    }

    private func column(_ items: [(String, String)]) -> some View {
        VStack(spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                HStack(alignment: .firstTextBaseline) {
                    Text(items[i].0 + ":").foregroundStyle(.secondary)
                    Spacer(minLength: 12)
                    Text(items[i].1).multilineTextAlignment(.trailing).textSelection(.enabled)
                }
                .font(.system(size: 12.5))
                .padding(.vertical, 6)
                if i < items.count - 1 { Divider() }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Partíciók arányos sávja jelmagyarázattal.
struct PartitionBar: View {
    let whole: DiskNode
    let parts: [DiskNode]
    var highlighted: String?
    var showLegend = true

    private struct Segment: Identifiable {
        let id: String
        let name: String
        let size: UInt64
        let color: Color
        let isFree: Bool
    }

    private var segments: [Segment] {
        var out: [Segment] = []
        var index = 0
        for seg in whole.layout {
            if let p = seg.partition {
                out.append(Segment(id: p.bsdName, name: p.displayName, size: seg.size, color: Palette.partitions[index % Palette.partitions.count], isFree: false))
                index += 1
            } else {
                out.append(Segment(id: seg.id, name: L("Szabad terület"), size: seg.size, color: Palette.idle, isFree: true))
            }
        }
        if out.isEmpty {
            out.append(Segment(id: "empty", name: whole.content.isEmpty ? L("Nincs partíció") : whole.schemeName, size: whole.size, color: Palette.idle, isFree: true))
        }
        return out
    }

    var body: some View {
        let segs = segments
        let total = Double(max(segs.reduce(0) { $0 + $1.size }, 1))
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { geo in
                let minW: CGFloat = 10
                let spacing: CGFloat = 2
                let available = geo.size.width - spacing * CGFloat(segs.count - 1)
                let raw = segs.map { max(minW, available * CGFloat(Double($0.size) / total)) }
                let scale = available / max(raw.reduce(0, +), 1)
                HStack(spacing: spacing) {
                    ForEach(segs.indices, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 4)
                            .fill(segs[i].color)
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(segs[i].id == highlighted ? 0.9 : 0), lineWidth: 2))
                            .frame(width: raw[i] * scale)
                    }
                }
            }
            .frame(height: 30)
            if showLegend {
            HStack(alignment: .top, spacing: 22) {
                ForEach(segs) { s in
                    HStack(alignment: .top, spacing: 6) {
                        RoundedRectangle(cornerRadius: 3).fill(s.color).frame(width: 11, height: 11).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.name).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            Text(Fmt.bytes(s.size)).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            }
        }
    }
}

/// A gyors próba mintahelyei a lemez címtartományán.
struct SampleStrip: View {
    let samples: [ProbeSample]
    let size: UInt64
    var realCapacity: UInt64?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Canvas { ctx, canvas in
                let h = canvas.height
                let bg = Path(roundedRect: CGRect(x: 0, y: 0, width: canvas.width, height: h), cornerRadius: 5)
                ctx.fill(bg, with: .color(Color.primary.opacity(0.07)))
                if let real = realCapacity, size > 0, real < size {
                    let x = canvas.width * CGFloat(Double(real) / Double(size))
                    ctx.fill(Path(CGRect(x: x, y: 0, width: canvas.width - x, height: h)), with: .color(Palette.bad.opacity(0.13)))
                }
                let w = max(3, min(7, canvas.width / CGFloat(max(samples.count, 1)) * 0.6))
                for s in samples {
                    let x = (canvas.width - w) * CGFloat(Double(s.offset) / Double(max(size, 1)))
                    let rect = CGRect(x: x, y: 3, width: w, height: h - 6)
                    ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(SampleStrip.color(s.state)))
                }
                if let real = realCapacity, size > 0, real < size {
                    let x = canvas.width * CGFloat(Double(real) / Double(size))
                    ctx.fill(Path(CGRect(x: x - 1, y: 0, width: 2, height: h)), with: .color(Color.primary))
                }
            }
            .frame(height: 34)
            HStack {
                Text("0").font(.system(size: 10)).foregroundStyle(.secondary)
                Spacer()
                if let real = realCapacity, real < size {
                    Text(L("valós határ: \(Fmt.bytes(real))")).font(.system(size: 10, weight: .semibold))
                    Spacer()
                }
                Text(Fmt.bytes(size)).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }
    }

    static func color(_ state: ProbeSample.State) -> Color {
        switch state {
        case .pending: return Color.gray.opacity(0.45)
        case .ok: return Palette.ok
        case .alias, .empty, .corrupt: return Palette.bad
        case .ioError: return Palette.warn
        }
    }
}

/// Felületi térkép: a lemez címtartománya cellákra bontva.
struct SurfaceMap: View, Equatable {
    let cells: [UInt8]
    var columns = 50

    var body: some View {
        let rows = max(1, Int((Double(max(cells.count, 1)) / Double(columns)).rounded(.up)))
        Canvas { ctx, canvas in
            let gap: CGFloat = 1.5
            let cw = (canvas.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
            let ch = (canvas.height - gap * CGFloat(rows - 1)) / CGFloat(rows)
            for (i, state) in cells.enumerated() {
                let r = i / columns, c = i % columns
                let rect = CGRect(x: CGFloat(c) * (cw + gap), y: CGFloat(r) * (ch + gap), width: cw, height: ch)
                ctx.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(SurfaceMap.color(state)))
            }
        }
        .frame(height: CGFloat(rows) * 13)
    }

    static func color(_ state: UInt8) -> Color {
        switch state {
        case CellState.written: return Palette.written
        case CellState.ok: return Palette.ok
        case CellState.bad: return Palette.bad
        case CellState.ioError: return Palette.warn
        default: return Palette.idle
        }
    }
}

struct LegendDot: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// Sebességgörbe (MB/s a pozíció függvényében).
struct SpeedChart: View, Equatable {
    /// A görbék csak bővülnek, ezért a pontok száma elég az összehasonlításhoz.
    static func == (a: SpeedChart, b: SpeedChart) -> Bool {
        a.xIsGigabytes == b.xIsGigabytes && a.lines.count == b.lines.count
            && zip(a.lines, b.lines).allSatisfy { $0.id == $1.id && $0.title == $1.title && $0.samples.count == $1.samples.count && $0.samples.last?.x == $1.samples.last?.x }
    }

    struct Line: Identifiable {
        let id: String
        let title: String
        let color: Color
        let samples: [SpeedSample]
    }

    let lines: [Line]
    var xIsGigabytes = true

    private struct Point: Identifiable {
        let id: String
        let series: String
        let x: Double
        let y: Double
    }

    private var divisor: Double { xIsGigabytes ? 1e9 : 1e6 }

    private var points: [Point] {
        lines.flatMap { line in
            line.samples.enumerated().map { Point(id: "\(line.id)-\($0.offset)", series: line.title, x: $0.element.x / divisor, y: $0.element.speed / 1e6) }
        }
    }

    var body: some View {
        let pts = points
        Chart(pts) { p in
            LineMark(x: .value(L("Pozíció"), p.x), y: .value("MB/s", p.y))
                .foregroundStyle(by: .value(L("Sorozat"), p.series))
                .interpolationMethod(.monotone)
                .lineStyle(StrokeStyle(lineWidth: 1.8))
        }
        .chartForegroundStyleScale(domain: lines.map { $0.title }, range: lines.map { $0.color })
        .chartXAxisLabel(xIsGigabytes ? L("Pozíció a lemezen (GB)") : L("Pozíció (MB)"))
        .chartYAxisLabel("MB/s")
        .chartLegend(position: .top, alignment: .leading)
        .frame(height: 190)
    }
}

/// Eredménysáv: nagy ikon + ítélet.
struct VerdictBanner: View {
    enum Tone { case good, bad, warn }
    let tone: Tone
    let title: String
    let subtitle: String

    var body: some View {
        let color: Color = tone == .good ? Palette.ok : (tone == .bad ? Palette.bad : Palette.warn)
        let symbol = tone == .good ? "checkmark.seal.fill" : (tone == .bad ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(color)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 17, weight: .bold))
                Text(subtitle).font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.13)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.45)))
    }
}

/// Futó művelet állapota megszakítás gombbal.
struct JobProgressPanel: View {
    @ObservedObject private var job: JobState
    @ObservedObject private var progress: ProgressState
    private let onCancel: () -> Void

    init(job: JobState, onCancel: @escaping () -> Void) {
        self.job = job
        progress = job.progress
        self.onCancel = onCancel
    }

    var body: some View {
        let now = progress.value
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(job.title).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text(Fmt.percent(now.fraction)).font(.system(size: 14, weight: .semibold)).monospacedDigit()
                }
                BarProgress(fraction: now.fraction)
                HStack(alignment: .center, spacing: 14) {
                    Text(job.cancelling ? L("Megszakítás…") : now.phase).font(.system(size: 12.5))
                    if now.speed > 0 {
                        Text(Fmt.speed(now.speed)).font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
                    }
                    if let eta = now.eta, eta > 2 {
                        Text(L("hátra kb. \(Fmt.duration(eta))")).font(.system(size: 12.5)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L("Megszakítás"), action: onCancel)
                        .buttonStyle(PillButtonStyle(kind: .secondary))
                        .disabled(job.cancelling)
                }
                if let last = job.log.last {
                    Text(last).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }
}

/// Szöveges részletek másolás gombbal.
struct DetailsText: View {
    let text: String

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L("Részletek")).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: {
                        Label(L("Másolás"), systemImage: "doc.on.doc").font(.system(size: 11.5))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                }
                Text(text)
                    .font(.system(size: 12))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension DiskNode {
    var symbolName: String {
        if !isWhole { return mountPoint != nil ? "externaldrive.fill" : "externaldrive" }
        if isDiskImage { return "opticaldiscdrive.fill" }
        if isInternal { return "internaldrive.fill" }
        if removable && size <= 600_000_000_000 && busProtocol != "SATA" { return "sdcard.fill" }
        return "externaldrive.fill"
    }

    /// „USB külső fizikai lemez • Fő rendszerindító rekord" jellegű alcím.
    var subtitle: String {
        if isWhole {
            var kind = isDiskImage ? L("Lemezkép") : L("\(busProtocol.isEmpty ? "" : busProtocol + " ")\(isInternal ? L("belső") : L("külső")) fizikai lemez")
            kind = kind.trimmingCharacters(in: .whitespaces)
            kind = kind.prefix(1).uppercased() + kind.dropFirst()
            return "\(kind) • \(schemeName)"
        }
        var s = typeName
        if let m = mountPoint { s += " • \(m)" } else { s += L(" • nincs csatolva") }
        return s
    }
}
