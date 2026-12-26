import SwiftUI
import AppKit

/// Jelölőnégyzet saját rajzolással (a képernyőn kívüli előnézetben is megjelenik).
struct CheckRow: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14))
                    .foregroundStyle(isOn ? Color.accentColor : Color.secondary)
                Text(title).font(.system(size: 12.5)).foregroundStyle(Color.primary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct ToolsView: View {
    @EnvironmentObject var model: AppModel
    let node: DiskNode
    let whole: DiskNode

    private var canModify: Bool { whole.allowsDestructive }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            MaintenanceStatus(whole: whole)
            mountCard
            firstAidCard
            smartCard
            imageCard
            wipeCard
        }
    }

    private func title(_ text: String, _ symbol: String) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 13, weight: .semibold))
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Csatolás és kiadás

    private var mountCard: some View {
        let mounted = whole.mountedVolumes.count
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                title(L("Csatolás és kiadás"), "eject")
                note(L("Kihúzás előtt mindig add ki a lemezt: ilyenkor a rendszer minden függőben lévő írást befejez, és leválasztja a köteteket. (\(mounted) kötet van csatolva.)"))
                HStack(spacing: 8) {
                    Button(L("Lemez kiadása")) { model.startEject(whole) }
                        .buttonStyle(PillButtonStyle())
                        .disabled(whole.isInternal)
                    Button(L("Összes kötet csatolása")) { model.startSetMounted(whole, whole: whole, mounted: true) }
                        .buttonStyle(PillButtonStyle(kind: .secondary))
                    Button(L("Összes leválasztása")) { model.startSetMounted(whole, whole: whole, mounted: false) }
                        .buttonStyle(PillButtonStyle(kind: .secondary))
                        .disabled(whole.isInternal || mounted == 0)
                }
                .disabled(model.isBusy)
            }
        }
    }

    // MARK: Elsősegély

    private var firstAidCard: some View {
        let target = node.isWhole ? L("a teljes lemez (partíciós térkép és minden kötet)") : "„\(node.displayName)” (\(node.bsdName))"
        return Card {
            VStack(alignment: .leading, spacing: 10) {
                title(L("Elsősegély"), "stethoscope")
                note(L("A fájlrendszer és a partíciós térkép épségének ellenőrzése, illetve javítása – ha a kötet nem csatolódik, hibát jelez, vagy szabálytalanul húzták ki. Cél: \(target). Az ellenőrzés semmit nem módosít."))
                HStack(spacing: 8) {
                    Button(L("Ellenőrzés")) { model.startFirstAid(node, whole: whole, repair: false) }
                        .buttonStyle(PillButtonStyle())
                    Button(L("Javítás…")) {
                        model.confirm = PendingConfirm(
                            title: L("Javítás indítása"),
                            message: L("A rendszer megpróbálja kijavítani a talált hibákat ezen: \(target). Súlyosan sérült fájlrendszernél a javítás adatvesztéssel is járhat – ha fontos adat van rajta, előbb készíts lemezképet."),
                            button: L("Javítás")) { model.startFirstAid(node, whole: whole, repair: true) }
                    }
                    .buttonStyle(PillButtonStyle(kind: .secondary))
                    .disabled(whole.isInternal)
                }
                .disabled(model.isBusy)
            }
        }
    }

    // MARK: SMART

    private var smartCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    title(L("Meghajtó állapota (SMART)"), "heart.text.square")
                    Spacer()
                    if model.smartLoading == whole.bsdName {
                        Text(L("Lekérdezés…")).font(.system(size: 12)).foregroundStyle(.secondary)
                    } else {
                        Button(model.smart[whole.bsdName] == nil ? L("Lekérdezés") : L("Frissítés")) { model.querySmart(whole) }
                            .buttonStyle(SmallButtonStyle())
                            .disabled(model.smartLoading != nil)
                    }
                }
                if let info = model.smart[whole.bsdName] {
                    if info.supported {
                        if let passed = info.passed {
                            HStack(spacing: 8) {
                                Image(systemName: passed ? "checkmark.seal.fill" : "xmark.octagon.fill")
                                    .foregroundStyle(passed ? Palette.ok : Palette.bad)
                                Text(passed ? L("A meghajtó önellenőrzése szerint minden rendben.") : L("A meghajtó HIBÁT jelez – mielőbb mentsd le róla az adatokat!"))
                                    .font(.system(size: 12.5, weight: .semibold))
                            }
                        }
                        if let wear = info.wearPercent {
                            HStack(spacing: 10) {
                                Text(L("Elhasználtság")).font(.system(size: 12)).foregroundStyle(.secondary)
                                BarProgress(fraction: wear / 100, color: wear < 70 ? Palette.ok : (wear < 90 ? Palette.warn : Palette.bad), height: 8)
                                Text("\(Int(wear)) %").font(.system(size: 12, weight: .semibold)).monospacedDigit()
                            }
                        }
                        InfoGrid(rows: info.rows)
                        if !info.attributes.isEmpty { attributeTable(info.attributes) }
                    }
                    if let message = info.message { note(message) }
                } else {
                    note(L("Belső és sok külső SSD/merevlemez lekérdezhető: hőmérséklet, üzemidő, elhasználtság, hibás szektorok. SD-kártyák és pendrive-ok általában nem adnak ilyen adatot – azoknál a Kapacitásteszt és a Sebességteszt mutatja meg az állapotot."))
                }
            }
        }
    }

    private func attributeTable(_ attributes: [SmartInfo.Attribute]) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text(L("Jellemző")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L("Érték")).frame(width: 50, alignment: .trailing)
                Text(L("Legrosszabb")).frame(width: 80, alignment: .trailing)
                Text(L("Küszöb")).frame(width: 56, alignment: .trailing)
                Text(L("Nyers")).frame(width: 130, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary).padding(.vertical, 4)
            ForEach(attributes) { a in
                Divider()
                HStack {
                    Text("\(a.id)  \(a.name)").frame(maxWidth: .infinity, alignment: .leading).lineLimit(1)
                    Text("\(a.value)").frame(width: 50, alignment: .trailing)
                    Text("\(a.worst)").frame(width: 80, alignment: .trailing)
                    Text("\(a.threshold)").frame(width: 56, alignment: .trailing)
                    Text(a.raw).frame(width: 130, alignment: .trailing).lineLimit(1)
                }
                .font(.system(size: 11.5)).monospacedDigit()
                .foregroundStyle(a.failing ? Palette.bad : Color.primary)
                .padding(.vertical, 3)
            }
        }
    }

    // MARK: Lemezkép

    private var imageCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                title(L("Lemezkép"), "opticaldiscdrive")
                note(L("Mentés: a teljes lemez bitről bitre egy fájlba kerül (minden partícióval együtt) – biztonsági másolatnak vagy klónozáshoz. Kiírás: egy lemezkép (.img, .iso, illetve tömörítve .xz, .gz, .zip, .bz2 – pl. Raspberry Pi rendszerkép) kerül a lemezre, felülírva annak teljes tartalmát."))
                HStack(spacing: 14) {
                    Button(L("Mentés fájlba…")) { chooseSaveLocation() }
                        .buttonStyle(PillButtonStyle())
                        .disabled(model.isBusy || whole.isInternal || whole.isSynthesized)
                    CheckRow(title: L("tömörítve (.gz)"), isOn: $model.imageCompress)
                    Spacer()
                }
                HStack(spacing: 14) {
                    Button(L("Lemezkép kiírása a lemezre…")) { chooseImageToRestore() }
                        .buttonStyle(PillButtonStyle(kind: .destructive))
                        .disabled(model.isBusy || !canModify)
                    CheckRow(title: L("kiírás után ellenőrzés visszaolvasással"), isOn: $model.imageVerify)
                    Spacer()
                }
                if whole.isInternal { note(L("A belső lemezről itt nem készíthető lemezkép, és nem írható rá.")) }
            }
        }
    }

    private func chooseSaveLocation() {
        let panel = NSSavePanel()
        panel.title = L("Lemezkép mentése")
        panel.prompt = L("Mentés")
        panel.canCreateDirectories = true
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let base = whole.displayName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(base) \(formatter.string(from: Date())).img" + (model.imageCompress ? ".gz" : "")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.startSaveImage(whole, to: url.path)
    }

    private func chooseImageToRestore() {
        let panel = NSOpenPanel()
        panel.title = L("Lemezkép kiválasztása")
        panel.prompt = L("Kiválasztás")
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        model.confirm = PendingConfirm(
            title: L("Minden adat törlődik!"),
            message: L("A(z) „\(url.lastPathComponent)” lemezkép (\(Fmt.bytes(size))) kerül a(z) „\(whole.displayName)” (\(Fmt.bytes(whole.size)), \(whole.bsdName)) lemezre. A lemez TELJES jelenlegi tartalma véglegesen felülíródik. Ez nem vonható vissza."),
            button: L("Lemezkép kiírása")) { model.startRestoreImage(whole, from: url.path) }
    }

    // MARK: Biztonságos törlés

    private var wipeCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 10) {
                title(L("Biztonságos törlés"), "flame")
                note(L("A sima formázás csak a tartalomjegyzéket írja újra – az adatok visszaállíthatók maradnak. Ez a művelet a lemez minden bájtját felülírja, így eladás vagy továbbadás előtt a régi tartalom nem nyerhető vissza. (Flash-tárolóknál a vezérlő tartalékterületein maradhat töredék – nagyon érzékeny adatnál fizikai megsemmisítés a biztos.)"))
                HStack(spacing: 10) {
                    Text(L("Felülírás:")).font(.system(size: 12.5))
                    ChipPicker(options: [(false, L("Nullákkal (gyorsabb)")), (true, L("Véletlen adattal"))], selection: $model.wipeRandom)
                }
                CheckRow(title: L("utána formázza újra a lemezt (hogy azonnal használható legyen)"), isOn: $model.wipeFormatAfter)
                if model.wipeFormatAfter {
                    HStack(spacing: 10) {
                        Text(L("Formátum:")).font(.system(size: 12.5))
                        ChipPicker(options: [(FileSystemChoice.exfat, "ExFAT"), (.fat32, "FAT32"), (.apfs, "APFS"), (.hfs, "Mac OS Extended")], selection: $model.formatFileSystem)
                        Text(L("Név:")).font(.system(size: 12.5)).padding(.leading, 8)
                        TextField(L("Névtelen"), text: $model.formatName).textFieldStyle(.roundedBorder).frame(width: 150)
                    }
                }
                HStack {
                    Button(L("Lemez felülírása…")) {
                        model.confirm = PendingConfirm(
                            title: L("Minden adat véglegesen törlődik!"),
                            message: L("A(z) „\(whole.displayName)” (\(Fmt.bytes(whole.size)), \(whole.bsdName)) lemez TELJES tartalmát felülírjuk \(model.wipeRandom ? L("véletlen adattal") : L("nullákkal")). Utána az adatok semmilyen módon nem állíthatók vissza."),
                            button: L("Felülírás")) { model.startWipe(whole) }
                    }
                    .buttonStyle(PillButtonStyle(kind: .destructive))
                    .disabled(model.isBusy || !canModify)
                    if !canModify { note(whole.isInternal ? L("A belső lemez nem törölhető innen.") : L("A lemez írásvédett.")) }
                }
            }
        }
    }
}
