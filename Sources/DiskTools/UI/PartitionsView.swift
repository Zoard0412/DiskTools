import SwiftUI

/// Kis, szöveges műveletgomb a táblázatsorokban.
struct SmallButtonStyle: ButtonStyle {
    var destructive = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let tint = destructive ? Palette.bad : Color.accentColor
        configuration.label
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(tint.opacity(configuration.isPressed ? 0.26 : 0.12)))
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}

/// A futó karbantartó művelet állapota, vagy – ha nem fut semmi – a legutóbbi eredménye.
struct MaintenanceStatus: View {
    @EnvironmentObject var model: AppModel
    let whole: DiskNode

    var body: some View {
        if let job = model.job {
            if job.diskBSD == whole.bsdName, job.kind == .maintenance {
                JobProgressPanel(job: job) { model.cancelJob() }
                MaintenanceLog(job: job)
            } else {
                Text(L("Jelenleg másik művelet fut (\(job.title)). Egyszerre egy művelet futhat."))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
        } else if let report = model.reports[whole.bsdName] {
            ReportCard(report: report) { model.reports.removeValue(forKey: whole.bsdName) }
        }
    }
}

struct MaintenanceLog: View {
    @ObservedObject var job: JobState

    var body: some View {
        if job.log.count > 1 {
            Card {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(job.log.suffix(8).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
    }
}

/// Egy befejezett művelet eredménye: ítélet + részletek.
struct ReportCard: View {
    let report: MaintenanceReport
    var onClose: (() -> Void)?

    var body: some View {
        let tone: VerdictBanner.Tone = report.tone == .good ? .good : (report.tone == .warn ? .warn : .bad)
        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .topTrailing) {
                VerdictBanner(tone: tone, title: report.title, subtitle: Fmt.timestamp(report.date))
                if let onClose {
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                    .help(L("Eredmény elrejtése"))
                }
            }
            if !report.lines.isEmpty {
                Card {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(L("Részletek")).font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(report.text, forType: .string)
                            } label: {
                                Label(L("Másolás"), systemImage: "doc.on.doc").font(.system(size: 11.5))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color.accentColor)
                        }
                        Text(report.lines.joined(separator: "\n"))
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

/// A tervezett elrendezés arányos sávja.
struct PlanBar: View {
    let rows: [LayoutRow]
    let diskSize: UInt64

    var body: some View {
        let fixed = rows.compactMap { $0.sizeBytes }.reduce(0, +)
        let rest = diskSize > fixed ? diskSize - fixed : 0
        let hasRemainder = rows.contains { $0.sizeBytes == nil }
        var sizes = rows.map { Double($0.sizeBytes ?? rest) }
        var colors: [Color] = []
        var index = 0
        for row in rows {
            if row.fileSystem == nil { colors.append(Palette.idle) } else {
                colors.append(Palette.partitions[index % Palette.partitions.count])
                index += 1
            }
        }
        if !hasRemainder, rest > diskSize / 200 {
            sizes.append(Double(rest))
            colors.append(Palette.idle)
        }
        let total = max(sizes.reduce(0, +), 1)
        return GeometryReader { geo in
            let spacing: CGFloat = 2
            let available = geo.size.width - spacing * CGFloat(max(sizes.count - 1, 0))
            let raw = sizes.map { max(8, available * CGFloat($0 / total)) }
            let scale = available / max(raw.reduce(0, +), 1)
            HStack(spacing: spacing) {
                ForEach(sizes.indices, id: \.self) { i in
                    RoundedRectangle(cornerRadius: 4).fill(colors[i]).frame(width: raw[i] * scale)
                }
            }
        }
        .frame(height: 22)
    }
}

struct PartitionsView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let whole: DiskNode

    private var canModify: Bool { whole.allowsDestructive }
    private var isGPT: Bool { whole.content == "GUID_partition_scheme" }
    private static let fsOptions: [(value: FileSystemChoice, label: String)] =
        [(.exfat, "ExFAT"), (.fat32, "FAT32"), (.apfs, "APFS"), (.hfs, "Mac OS Extended")]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MaintenanceStatus(whole: whole)
            mapCard
            if let action = model.partitionAction { actionCard(action) }
            if canModify {
                layoutEditor
            } else {
                Card {
                    Label(whole.isInternal
                          ? L("A belső lemez partícióit a DiskTools biztonsági okból nem módosítja – itt csak megtekinthetők.")
                          : L("Ez a lemez írásvédett vagy nem fizikai lemez, ezért a partíciói nem módosíthatók."),
                          systemImage: "lock.fill")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { model.resetLayout(for: whole) }
        .onChange(of: whole.bsdName) { _, _ in
            model.resetLayout(for: whole)
            model.partitionAction = nil
        }
    }

    // MARK: Partíciós térkép

    private var highlighted: String? {
        guard !node.isWhole else { return nil }
        return whole.children.first { $0.bsdName == node.bsdName || $0.children.contains { $0.bsdName == node.bsdName } }?.bsdName
    }

    private var mapCard: some View {
        let layout = whole.layout
        var colorIndex = 0
        var colors: [String: Color] = [:]
        for seg in layout where seg.partition != nil {
            colors[seg.id] = Palette.partitions[colorIndex % Palette.partitions.count]
            colorIndex += 1
        }
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("Partíciós térkép")).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Text(whole.schemeName).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                PartitionBar(whole: whole, parts: whole.isVolumeWithoutMap ? [whole] : whole.children, highlighted: highlighted, showLegend: false)
                if whole.isVolumeWithoutMap {
                    Text(L("A kötet közvetlenül a lemezen van, partíciós térkép nélkül. Újraformázni a lenti „Lemez törlése és particionálása” résszel lehet."))
                        .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if layout.isEmpty || whole.children.isEmpty {
                    Text(L("A lemezen nincs partíció. Lent a „Lemez törlése és particionálása” résszel hozhatsz létre."))
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(Array(layout.enumerated()), id: \.element.id) { i, seg in
                        if i > 0 { Divider() }
                        if let p = seg.partition {
                            partitionRow(p, color: colors[seg.id] ?? Palette.idle, nested: false)
                            ForEach(p.children, id: \.bsdName) { child in
                                Divider().padding(.leading, 22)
                                partitionRow(child, color: colors[seg.id] ?? Palette.idle, nested: true)
                            }
                        } else {
                            freeRow(seg)
                        }
                    }
                }
            }
        }
    }

    private func partitionRow(_ p: DiskNode, color: Color, nested: Bool) -> some View {
        var detail = "\(p.bsdName) · \(p.typeName)"
        if let m = p.mountPoint { detail += " · \(m)" } else if p.volumeKind != nil { detail += L(" · nincs csatolva") }
        if let free = p.freeBytes, p.mountPoint != nil { detail += L(" · szabad: \(Fmt.bytes(free))") }
        let info = HStack(spacing: 10) {
            if nested {
                Image(systemName: "arrow.turn.down.right").font(.system(size: 10)).foregroundStyle(.secondary).frame(width: 12).padding(.leading, 22)
            } else {
                RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 12, height: 12)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(p.displayName).font(.system(size: 13, weight: nested ? .regular : .semibold)).lineLimit(1)
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(Fmt.bytes(p.size)).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(.secondary)
        }
        // Ha a gombok a hosszabb nyelveken nem férnek a sorba, alá kerülnek.
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                info
                if !whole.isInternal { partitionButtons(p, nested: nested) }
            }
            VStack(alignment: .trailing, spacing: 6) {
                info
                if !whole.isInternal { partitionButtons(p, nested: nested) }
            }
        }
        .padding(.vertical, 7)
    }

    private func partitionButtons(_ p: DiskNode, nested: Bool) -> some View {
        let isStore = !p.children.isEmpty
        return HStack(spacing: 5) {
            if !isStore, p.mountPoint != nil {
                Button(L("Leválasztás")) { model.startSetMounted(p, whole: whole, mounted: false) }
                    .buttonStyle(SmallButtonStyle())
                Button(L("Átnevezés")) {
                    model.actionName = p.volumeName ?? ""
                    model.partitionAction = .rename(p.bsdName)
                }
                .buttonStyle(SmallButtonStyle())
            } else if !isStore, p.volumeKind != nil {
                Button(L("Csatolás")) { model.startSetMounted(p, whole: whole, mounted: true) }
                    .buttonStyle(SmallButtonStyle())
            }
            if canModify, !p.isWhole {
                Button(L("Formázás")) {
                    let current = Operations.fileSystemChoice(of: p)
                    model.actionFileSystem = nested ? .apfs : (isStore ? .apfs : (current ?? DiskOps.recommendedFileSystem(forSize: p.size)))
                    model.actionName = p.volumeName ?? L("Névtelen")
                    model.partitionAction = .format(p.bsdName)
                }
                .buttonStyle(SmallButtonStyle())
                if !nested {
                    Button(L("Törlés")) {
                        model.confirm = PendingConfirm(
                            title: L("Partíció törlése"),
                            message: L("A(z) „\(p.displayName)” partíció (\(p.bsdName), \(Fmt.bytes(p.size))) és minden rajta lévő adat véglegesen törlődik, a helye szabad terület lesz. Ez nem vonható vissza."),
                            button: L("Partíció törlése")) { model.startDeletePartition(p, whole: whole) }
                    }
                    .buttonStyle(SmallButtonStyle(destructive: true))
                }
            }
        }
        .disabled(model.isBusy)
    }

    private func freeRow(_ seg: LayoutSegment) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 3).fill(Palette.idle).frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(L("Szabad terület")).font(.system(size: 13)).foregroundStyle(.secondary)
                Text(L("nincs lefoglalva · kezdete: \(Fmt.bytes(seg.offset))")).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Text(Fmt.bytes(seg.size)).font(.system(size: 12.5)).monospacedDigit().foregroundStyle(.secondary)
            if canModify, !whole.children.isEmpty {
                Button(L("Új partíció ide")) {
                    if isGPT {
                        model.actionFileSystem = DiskOps.recommendedFileSystem(forSize: seg.size)
                        model.actionName = L("Névtelen")
                        model.actionSizeText = ""
                        model.partitionAction = .create(seg.offset)
                    } else {
                        model.alertMessage = L("Meglévő partíciók mellé csak GUID (GPT) partíciós térképen lehet újat létrehozni. Ezen a lemezen (\(whole.schemeName)) ehhez a teljes lemezt újra kell particionálni – lásd lent a „Lemez törlése és particionálása” részt.")
                    }
                }
                .buttonStyle(SmallButtonStyle())
                .disabled(model.isBusy)
            }
        }
        .padding(.vertical, 7)
    }

    // MARK: Sorművelet szerkesztője

    @ViewBuilder
    private func actionCard(_ action: PartitionAction) -> some View {
        switch action {
        case .format(let bsd):
            if let p = DiskInventory.find(bsd, in: [whole]) {
                let onlyAPFS = p.isSynthesized || (p.volumeKind == "apfs" && p.partitionOffset == nil)
                Card {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("„\(p.displayName)” (\(p.bsdName), \(Fmt.bytes(p.size))) formázása")).font(.system(size: 13, weight: .semibold))
                        HStack(spacing: 10) {
                            Text(L("Formátum:")).font(.system(size: 12.5))
                            ChipPicker(options: onlyAPFS ? [(.apfs, "APFS")] : Self.fsOptions, selection: $model.actionFileSystem)
                            Text(L("Név:")).font(.system(size: 12.5)).padding(.leading, 8)
                            TextField(L("Névtelen"), text: $model.actionName).textFieldStyle(.roundedBorder).frame(width: 150)
                        }
                        Text(model.actionFileSystem.hint + nameNote(model.actionFileSystem, model.actionName))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        HStack(spacing: 8) {
                            Button(L("Formázás…")) {
                                model.confirm = PendingConfirm(
                                    title: L("Partíció formázása"),
                                    message: L("A(z) „\(p.displayName)” partíción (\(p.bsdName), \(Fmt.bytes(p.size))) lévő minden adat véglegesen törlődik. A lemez többi partíciója érintetlen marad."),
                                    button: L("Formázás")) { model.startFormatPartition(p, whole: whole) }
                            }
                            .buttonStyle(PillButtonStyle(kind: .destructive))
                            .disabled(model.isBusy)
                            Button(L("Mégse")) { model.partitionAction = nil }.buttonStyle(PillButtonStyle(kind: .secondary))
                        }
                    }
                }
            }
        case .rename(let bsd):
            if let p = DiskInventory.find(bsd, in: [whole]) {
                Card {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("„\(p.displayName)” átnevezése")).font(.system(size: 13, weight: .semibold))
                        HStack(spacing: 10) {
                            Text(L("Új név:")).font(.system(size: 12.5))
                            TextField(L("Név"), text: $model.actionName).textFieldStyle(.roundedBorder).frame(width: 220)
                            Button(L("Átnevezés")) { model.startRename(p, whole: whole) }
                                .buttonStyle(PillButtonStyle())
                                .disabled(model.isBusy || model.actionName.trimmingCharacters(in: .whitespaces).isEmpty)
                            Button(L("Mégse")) { model.partitionAction = nil }.buttonStyle(PillButtonStyle(kind: .secondary))
                        }
                        if let fs = Operations.fileSystemChoice(of: p) {
                            let note = nameNote(fs, model.actionName)
                            if !note.isEmpty { Text(note.trimmingCharacters(in: .whitespaces)).font(.system(size: 11)).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
        case .create(let offset):
            if let seg = whole.layout.first(where: { $0.isFree && $0.offset == offset }) {
                Card {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("Új partíció a szabad területre (\(Fmt.bytes(seg.size)))")).font(.system(size: 13, weight: .semibold))
                        HStack(spacing: 10) {
                            Text(L("Formátum:")).font(.system(size: 12.5))
                            ChipPicker(options: Self.fsOptions, selection: $model.actionFileSystem)
                        }
                        HStack(spacing: 10) {
                            Text(L("Név:")).font(.system(size: 12.5))
                            TextField(L("Névtelen"), text: $model.actionName).textFieldStyle(.roundedBorder).frame(width: 150)
                            Text(L("Méret:")).font(.system(size: 12.5)).padding(.leading, 8)
                            TextField(L("teljes"), text: $model.actionSizeText).textFieldStyle(.roundedBorder).frame(width: 70)
                            let typed = model.actionSizeText.trimmingCharacters(in: .whitespaces)
                            if typed.isEmpty || LayoutRow.bytes(fromGB: typed) != nil {
                                Text(L("GB (üresen: a teljes szabad terület)")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            } else {
                                Text(L("Hibás méret – pl. 4 vagy 0,5")).font(.system(size: 11.5)).foregroundStyle(Palette.warn)
                            }
                        }
                        HStack(spacing: 8) {
                            Button(L("Létrehozás")) { model.startCreatePartition(whole, freeOffset: offset) }
                                .buttonStyle(PillButtonStyle())
                                .disabled(model.isBusy)
                            Button(L("Mégse")) { model.partitionAction = nil }.buttonStyle(PillButtonStyle(kind: .secondary))
                        }
                    }
                }
            }
        }
    }

    /// Megjegyzés, ha a fájlrendszer szabályai miatt a név módosulni fog.
    private func nameNote(_ fs: FileSystemChoice, _ name: String) -> String {
        let clean = fs.sanitizedName(name)
        let typed = name.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty || clean == typed ? "" : L("  A kötet neve ez lesz: „\(clean)”.")
    }

    // MARK: Teljes újraparticionálás

    private var layoutError: String? {
        if model.layoutRows.contains(where: { !$0.sizeIsValid }) { return L("Hibás méret – számot adj meg GB-ban (pl. 4 vagy 0,5).") }
        do {
            try Operations.validate(parts: model.layoutSpecs, scheme: model.layoutScheme, diskSize: whole.size)
            return nil
        } catch {
            return "\(error)"
        }
    }

    private var schemeHint: String {
        switch model.layoutScheme {
        case .mbr: return L("MBR: SD-kártyákhoz, pendrive-okhoz, fényképezőgépekhez, TV-khez, Windowshoz – legfeljebb 4 partíció és 2 TB.")
        case .gpt: return L("GUID (GPT): Machez és modern gépekhez, nagy lemezekhez; APFS-hez kötelező. Utólag is lehet partíciót hozzáadni és törölni.")
        case .apm: return L("Apple partíciós térkép: csak nagyon régi (PowerPC) Macekhez.")
        }
    }

    private var layoutEditor: some View {
        let single = model.layoutRows.count == 1
        let error = layoutError
        return Card {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(L("Lemez törlése és particionálása")).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button(L("Alaphelyzet")) { model.resetLayout(for: whole, force: true) }.buttonStyle(SmallButtonStyle())
                }
                Text(L("Az egész lemezt újra felosztja – minden meglévő adat törlődik. Egy sor: egyetlen kötet az egész lemezen (sima formázás). Több sorral több partíció készül."))
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    Text(L("Partíciós térkép:")).font(.system(size: 12.5))
                    ChipPicker(options: [(PartitionScheme.mbr, "MBR"), (.gpt, "GUID (GPT)"), (.apm, "Apple")], selection: $model.layoutScheme)
                }
                Text(schemeHint).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                PlanBar(rows: model.layoutRows, diskSize: whole.size)
                VStack(spacing: 7) {
                    ForEach(Array(model.layoutRows.enumerated()), id: \.element.id) { i, _ in
                        layoutRow(i)
                    }
                }
                HStack(spacing: 10) {
                    Button {
                        model.addLayoutRow(diskSize: whole.size)
                    } label: {
                        Label(L("Partíció hozzáadása"), systemImage: "plus")
                    }
                    .buttonStyle(SmallButtonStyle())
                    .disabled(model.layoutRows.count >= (model.layoutScheme == .mbr ? 4 : 16))
                    Spacer()
                    if let error {
                        Text(error).font(.system(size: 11.5)).foregroundStyle(Palette.warn).multilineTextAlignment(.trailing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button(single ? L("Törlés és formázás…") : L("Particionálás…")) {
                        let summary = model.layoutRows.map { row -> String in
                            let size = row.sizeBytes.map { Fmt.bytes($0) } ?? L("a maradék hely")
                            guard let fs = row.fileSystem else { return L("• szabadon hagyott terület – \(size)") }
                            return "• „\(fs.sanitizedName(row.name))” – \(fs.title), \(size)"
                        }.joined(separator: "\n")
                        model.confirm = PendingConfirm(
                            title: L("Minden adat törlődik!"),
                            message: L("A(z) „\(whole.displayName)” (\(Fmt.bytes(whole.size)), \(whole.bsdName)) lemez TELJES tartalma véglegesen törlődik, és ez az elrendezés jön létre (\(model.layoutScheme.title)):\n\(summary)\n\nEz nem vonható vissza."),
                            button: single ? L("Törlés és formázás") : L("Törlés és particionálás")) { model.startRepartition(whole) }
                    }
                    .buttonStyle(PillButtonStyle(kind: .destructive))
                    .disabled(model.isBusy || error != nil)
                }
            }
        }
    }

    private func layoutRow(_ i: Int) -> some View {
        let row = model.layoutRows[i]
        let partitionIndex = model.layoutRows.prefix(i).filter { $0.fileSystem != nil }.count
        let color = row.fileSystem == nil ? Palette.idle : Palette.partitions[partitionIndex % Palette.partitions.count]
        let options: [(value: FileSystemChoice?, label: String)] =
            [(.exfat, "ExFAT"), (.fat32, "FAT32"), (.apfs, "APFS"), (.hfs, "Mac OS"), (nil, L("Üres hely"))]
        return HStack(spacing: 8) {
            RoundedRectangle(cornerRadius: 3).fill(color).frame(width: 12, height: 12)
            TextField(L("Név"), text: Binding(get: { model.layoutRows[safe: i]?.name ?? "" }, set: { if model.layoutRows.indices.contains(i) { model.layoutRows[i].name = $0 } }))
                .textFieldStyle(.roundedBorder)
                .frame(width: 140)
                .disabled(row.fileSystem == nil)
            ChipPicker(options: options, selection: Binding(get: { model.layoutRows[safe: i]?.fileSystem ?? nil },
                                                            set: { if model.layoutRows.indices.contains(i) { model.layoutRows[i].fileSystem = $0 } }))
            Spacer(minLength: 6)
            TextField(L("maradék"), text: Binding(get: { model.layoutRows[safe: i]?.sizeText ?? "" }, set: { if model.layoutRows.indices.contains(i) { model.layoutRows[i].sizeText = $0 } }))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 74)
            Text(Fmt.unit("GB")).font(.system(size: 12)).foregroundStyle(.secondary)
            Button {
                if model.layoutRows.indices.contains(i), model.layoutRows.count > 1 { model.layoutRows.remove(at: i) }
            } label: {
                Image(systemName: "minus.circle.fill").font(.system(size: 14)).foregroundStyle(model.layoutRows.count > 1 ? Palette.bad : Color.secondary.opacity(0.3))
            }
            .buttonStyle(.plain)
            .disabled(model.layoutRows.count <= 1)
            .help(L("Sor eltávolítása"))
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
