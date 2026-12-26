import SwiftUI

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 0) {
            SidebarView()
                .frame(width: 270)
            Divider()
            Group {
                if let node = model.selectedNode {
                    DetailView(node: node, whole: model.wholeDisk(of: node))
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "externaldrive.badge.questionmark").font(.system(size: 44)).foregroundStyle(.secondary)
                        Text(L("Válassz egy lemezt a bal oldali listából")).font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Adatvesztéssel járó műveletek megerősítése (külön nézeten, mint az üzenetablak).
            .alert(model.confirm?.title ?? "", isPresented: Binding(get: { model.confirm != nil }, set: { if !$0 { model.confirm = nil } }),
                   presenting: model.confirm) { pending in
                Button(pending.button, role: .destructive) { pending.action() }
                Button(L("Mégse"), role: .cancel) {}
            } message: { pending in
                Text(pending.message)
            }
        }
        .frame(minWidth: 1000, minHeight: 660)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("DiskTools", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.alertMessage = nil } })) {
            Button(L("Rendben")) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

// MARK: - Oldalsáv

struct SidebarView: View {
    @EnvironmentObject var model: AppModel

    private struct Row: Identifiable {
        let node: DiskNode
        let depth: Int
        var id: String { node.bsdName }
    }

    /// „DiskTools 1.0 · 20261215.0210” – ebből látszik, melyik fordítás fut éppen.
    static let versionLabel: String = {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? L("fejlesztői")
        let build = info?["CFBundleVersion"] as? String ?? "–"
        return "DiskTools \(version) · \(build)"
    }()

    private func rows(for disks: [DiskNode]) -> [Row] {
        var out: [Row] = []
        func add(_ n: DiskNode, _ depth: Int) {
            out.append(Row(node: n, depth: depth))
            for c in model.visibleChildren(of: n) { add(c, depth + 1) }
        }
        disks.forEach { add($0, 0) }
        return out
    }

    var body: some View {
        let visible = model.visibleDisks
        let groups: [(String, [DiskNode])] = [
            (L("Külső"), visible.filter { !$0.isInternal && !$0.isDiskImage }),
            (L("Belső"), visible.filter { $0.isInternal && !$0.isDiskImage }),
            (L("Lemezképek"), visible.filter { $0.isDiskImage }),
        ]
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(groups.indices, id: \.self) { g in
                        if !groups[g].1.isEmpty {
                            Text(groups[g].0)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, g == 0 ? 4 : 14)
                                .padding(.bottom, 3)
                            ForEach(rows(for: groups[g].1)) { row in
                                SidebarRow(node: row.node, depth: row.depth,
                                           selected: model.selection == row.node.bsdName,
                                           busy: model.job?.diskBSD == row.node.bsdName)
                                    .onTapGesture { model.selection = row.node.bsdName }
                            }
                        }
                    }
                    if visible.allSatisfy({ $0.isInternal || $0.isDiskImage }) {
                        Text(L("Nincs csatlakoztatva külső lemez.\nDugj be egy pendrive-ot, SD-kártyát vagy külső meghajtót."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .padding(10)
                    }
                }
                .padding(8)
            }
            Divider()
            HStack(spacing: 10) {
                Button {
                    model.refresh()
                } label: {
                    Label(L("Frissítés"), systemImage: "arrow.clockwise").font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                Spacer()
                Button {
                    model.showAllDevices.toggle()
                } label: {
                    Label(model.showAllDevices ? L("Kevesebb") : L("Minden eszköz"), systemImage: model.showAllDevices ? "eye.slash" : "eye")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .help(L("A rendszer rejtett kötetei és lemezképei is látszanak"))
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            HStack {
                Text(SidebarView.versionLabel)
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                SettingsLink {
                    Image(systemName: "gearshape").font(.system(size: 12)).foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Beállítások"))
                .accessibilityLabel(L("Beállítások"))
            }
                .padding(.horizontal, 12)
                .padding(.top, 3)
                .padding(.bottom, 7)
        }
        .background(Color.primary.opacity(0.03))
    }
}

struct SidebarRow: View {
    let node: DiskNode
    let depth: Int
    let selected: Bool
    let busy: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: node.symbolName)
                .font(.system(size: node.isWhole ? 15 : 12))
                .foregroundStyle(selected ? Color.white : (node.mountPoint == nil && !node.isWhole ? Color.secondary : Color.accentColor))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 0) {
                Text(node.displayName)
                    .font(.system(size: 12.5, weight: node.isWhole ? .semibold : .regular))
                    .lineLimit(1)
                Text(node.isWhole ? Fmt.bytes(node.size) : "\(Fmt.bytes(node.size)) · \(node.typeName)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if busy {
                Image(systemName: "gearshape.2.fill").font(.system(size: 11)).foregroundStyle(selected ? Color.white : Palette.warn)
            }
        }
        .foregroundStyle(selected ? Color.white : Color.primary)
        .padding(.leading, 8 + CGFloat(depth) * 16)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.accentColor : Color.clear))
        .contentShape(Rectangle())
    }
}

// MARK: - Részletek

struct DetailView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let whole: DiskNode

    var body: some View {
        VStack(spacing: 0) {
            header
            tabBar
            Divider()
            ScrollView {
                Group {
                    switch model.tab {
                    case .overview: OverviewView(node: node, whole: whole)
                    case .capacity: CapacityView(node: node, whole: whole)
                    case .speed: SpeedView(node: node, whole: whole)
                    case .partitions: PartitionsView(node: node, whole: whole)
                    case .tools: ToolsView(node: node, whole: whole)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: node.symbolName)
                .font(.system(size: 38))
                .foregroundStyle(node.isInternal ? Color.secondary : Palette.warn)
                .frame(width: 54)
            VStack(alignment: .leading, spacing: 2) {
                Text(node.displayName).font(.system(size: 22, weight: .bold)).lineLimit(1)
                Text(node.subtitle).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(Fmt.bytes(node.size))
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.25)))
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 12)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(DetailTab.allCases) { tab in
                let selected = model.tab == tab
                Button {
                    model.tab = tab
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: tab.symbol).font(.system(size: 12))
                        Text(tab.title).font(.system(size: 13, weight: selected ? .semibold : .regular)).lineLimit(1).fixedSize()
                    }
                    .foregroundStyle(selected ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 7).fill(selected ? Color.accentColor.opacity(0.14) : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

// MARK: - Áttekintés

struct OverviewView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let whole: DiskNode

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Card {
                PartitionBar(whole: whole, parts: whole.children, highlighted: node.isWhole ? nil : partitionID)
            }
            if let total = node.totalBytes, let free = node.freeBytes, total > 0 {
                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(L("Foglaltság")).font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Text(L("\(Fmt.bytes(total - min(free, total))) foglalt · \(Fmt.bytes(free)) szabad"))
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                        BarProgress(fraction: Double(total - min(free, total)) / Double(total), color: Palette.written, height: 10)
                    }
                }
            }
            Card {
                InfoGrid(rows: infoRows)
            }
            lastResults
        }
    }

    /// A kijelölt csomópontot tartalmazó partíció azonosítója (APFS-kötetnél a hordozó partíció).
    private var partitionID: String {
        whole.children.first { $0.bsdName == node.bsdName || $0.children.contains { $0.bsdName == node.bsdName } }?.bsdName ?? node.bsdName
    }

    private var infoRows: [(String, String)] {
        var rows: [(String, String)] = []
        if node.isWhole {
            rows.append((L("Hely"), node.locationName))
            rows.append((L("Kapcsolat"), node.busProtocol.isEmpty ? "–" : node.busProtocol))
            rows.append((L("Partíciós térkép"), node.schemeName))
            rows.append((L("Gyártó / modell"), [node.vendor, node.model].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ").nonEmpty ?? "–"))
            rows.append((L("Cserélhető"), node.removable ? L("Igen") : L("Nem")))
            rows.append((L("Írható"), node.writable ? L("Igen") : L("Nem (írásvédett)")))
            rows.append((L("Kapacitás"), Fmt.bytes(node.size)))
            rows.append((L("Pontos méret"), Fmt.exactBytes(node.size)))
            rows.append((L("Blokkméret"), L("\(node.blockSize) bájt")))
            rows.append((L("Partíciók száma"), "\(node.children.count)"))
            rows.append((L("Eszköz"), node.bsdName))
            if !node.revision.trimmingCharacters(in: .whitespaces).isEmpty { rows.append(("Firmware", node.revision.trimmingCharacters(in: .whitespaces))) }
        } else {
            rows.append((L("Típus"), node.typeName))
            rows.append((L("Csatolási pont"), node.mountPoint ?? L("nincs csatolva")))
            rows.append((L("Méret"), Fmt.bytes(node.size)))
            rows.append((L("Pontos méret"), Fmt.exactBytes(node.size)))
            if let free = node.freeBytes { rows.append((L("Szabad hely"), Fmt.bytes(free))) }
            if let offset = node.partitionOffset { rows.append((L("Kezdete a lemezen"), Fmt.bytes(offset))) }
            rows.append((L("Eszköz"), node.bsdName))
            rows.append((L("Lemez"), "\(whole.displayName) (\(whole.bsdName))"))
            rows.append((L("Hely"), whole.locationName))
            if let u = node.volumeUUID ?? node.mediaUUID { rows.append(("UUID", u)) }
        }
        return rows
    }

    @ViewBuilder
    private var lastResults: some View {
        let cap = model.capacityResults[whole.bsdName]
        let spd = model.speedResults[whole.bsdName]
        if cap != nil || spd != nil {
            Card {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L("Legutóbbi mérések")).font(.system(size: 13, weight: .semibold))
                    if let cap {
                        let summary = CapacitySummary(cap.outcome)
                        HStack(spacing: 8) {
                            Circle().fill(summary.tone == .good ? Palette.ok : (summary.tone == .bad ? Palette.bad : Palette.warn)).frame(width: 9, height: 9)
                            Text(L("Kapacitás: \(summary.title)")).font(.system(size: 12.5))
                            Spacer()
                            Text(Fmt.timestamp(cap.date)).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    if let spd {
                        HStack(spacing: 8) {
                            Circle().fill(Palette.read).frame(width: 9, height: 9)
                            Text(L("Sebesség: olvasás \(Fmt.speed(spd.seqRead ?? 0))\(spd.seqWrite.map { L(", írás \(Fmt.speed($0))") } ?? "")")).font(.system(size: 12.5))
                            Spacer()
                            Text(Fmt.timestamp(spd.date)).font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
