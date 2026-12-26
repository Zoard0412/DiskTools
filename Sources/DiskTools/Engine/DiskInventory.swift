import Foundation
import IOKit
import DiskArbitration

/// Egy lemez, partíció vagy kötet a rendszerben.
struct DiskNode: Identifiable, Hashable {
    var bsdName: String                 // disk12, disk12s1
    var isWhole: Bool
    var size: UInt64
    var blockSize: Int
    var content: String                 // FDisk_partition_scheme, Windows_FAT_32, …
    var mediaName: String
    var vendor: String
    var model: String
    var revision: String
    var busProtocol: String
    var isInternal: Bool
    var removable: Bool
    var ejectable: Bool
    var writable: Bool
    var isDiskImage: Bool
    var isSynthesized: Bool             // APFS-tároló (nem fizikai lemez)
    var physicalStore: String?          // szintetizált lemeznél a hordozó partíció
    var partitionOffset: UInt64?
    var volumeName: String?
    var volumeKind: String?             // msdos, exfat, apfs, hfs, …
    var volumeType: String?             // „MS-DOS (FAT32)” jellegű megnevezés
    var mountPoint: String?
    var volumeUUID: String?
    var mediaUUID: String?
    var mountable: Bool
    var totalBytes: UInt64?
    var freeBytes: UInt64?
    var containerName: String?          // partíciónál: a rajta lévő APFS-tároló BSD neve
    var children: [DiskNode] = []

    var id: String { bsdName }
    var childrenOrNil: [DiskNode]? { children.isEmpty ? nil : children }

    /// A teljes lemez BSD neve (disk12s1 → disk12).
    var wholeName: String { DiskNode.wholeName(of: bsdName) }

    static func wholeName(of bsd: String) -> String {
        guard bsd.hasPrefix("disk") else { return bsd }
        let rest = bsd.dropFirst(4)
        if let s = rest.firstIndex(of: "s") { return "disk" + rest[rest.startIndex..<s] }
        return bsd
    }

    var diskNumber: Int { Int(wholeName.dropFirst(4)) ?? 0 }

    var partitionIndex: Int {
        let rest = bsdName.dropFirst(4)
        guard let s = rest.firstIndex(of: "s") else { return 0 }
        let tail = rest[rest.index(after: s)...]
        return Int(tail.prefix { $0.isNumber }) ?? 0
    }

    var displayName: String {
        if isWhole {
            if isSynthesized { return L("APFS-tároló (\(bsdName))") }
            let n = mediaName.trimmingCharacters(in: .whitespaces)
            if !n.isEmpty { return n }
            let vm = [vendor, model].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
            return vm.isEmpty ? bsdName : vm
        }
        if let v = volumeName, !v.isEmpty { return v }
        if let c = containerName { return L("APFS-tároló (\(c))") }
        return "\(DiskNode.typeName(content)) (\(bsdName))"
    }

    /// A partíciós térkép magyar neve.
    var schemeName: String {
        if isVolumeWithoutMap { return L("Nincs partíciós térkép") }
        switch content {
        case "FDisk_partition_scheme": return L("Fő rendszerindító rekord (MBR)")
        case "GUID_partition_scheme": return L("GUID partíciós térkép (GPT)")
        case "Apple_partition_scheme": return L("Apple partíciós térkép")
        case "": return L("Nincs partíciós térkép")
        default: return isSynthesized ? L("APFS-tároló") : DiskNode.typeName(content)
        }
    }

    /// A fájlrendszer közvetlenül a lemezen van, partíciós térkép nélkül (sok gyári pendrive és kártya ilyen).
    var isVolumeWithoutMap: Bool { isWhole && !isSynthesized && children.isEmpty && !(volumeKind ?? "").isEmpty }

    /// Fájlrendszer / partíciótípus rövid magyar neve.
    var typeName: String {
        if let t = volumeType, !t.isEmpty { return t }
        if let k = volumeKind, !k.isEmpty {
            switch k {
            case "msdos": return "MS-DOS (FAT)"
            case "exfat": return "ExFAT"
            case "apfs": return "APFS"
            case "hfs": return "Mac OS Extended (HFS+)"
            case "ntfs": return "NTFS"
            default: return k
            }
        }
        return DiskNode.typeName(content)
    }

    static func typeName(_ content: String) -> String {
        switch content {
        case "Windows_FAT_32": return "FAT32"
        case "Windows_FAT_16", "DOS_FAT_16", "DOS_FAT_12": return "FAT16"
        case "Windows_NTFS": return "NTFS / ExFAT"
        case "Linux": return "Linux"
        case "Linux_Swap": return L("Linux lapozó")
        case "Linux_LVM": return "Linux LVM"
        case "EFI": return L("EFI rendszerpartíció")
        case "Apple_APFS", "7C3457EF-0000-11AA-AA11-00306543ECAC", "41504653-0000-11AA-AA11-00306543ECAC": return L("APFS-tároló")
        case "Apple_HFS", "48465300-0000-11AA-AA11-00306543ECAC": return "Mac OS Extended (HFS+)"
        case "Apple_APFS_ISC", "69646961-6700-11AA-AA11-00306543ECAC": return L("APFS (rendszerindító)")
        case "Apple_APFS_Recovery", "52637672-7900-11AA-AA11-00306543ECAC": return L("APFS (helyreállító)")
        case "Apple_Boot", "426F6F74-0000-11AA-AA11-00306543ECAC": return L("Apple rendszerindító")
        case "C12A7328-F81F-11D2-BA4B-00A0C93EC93B": return L("EFI rendszerpartíció")
        case "Microsoft Basic Data", "EBD0A0A2-B9E5-4433-87C0-68B6B72699C7": return L("Microsoft alapadat")
        case "Microsoft Reserved", "E3C9E316-0B5C-4DB8-817D-F92DF00215AE": return L("Microsoft fenntartott")
        case "0FC63DAF-8483-4772-8E79-3D69D8477DE4": return "Linux"
        case "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F": return L("Linux lapozó")
        case "": return L("Ismeretlen / üres")
        default: return content
        }
    }

    var locationName: String {
        if isDiskImage { return L("Lemezkép") }
        return isInternal ? L("Belső") : L("Külső")
    }

    /// Erről a lemezről fut a rendszer (külső lemezről indított Macen ez külső is lehet).
    var hostsRunningSystem: Bool {
        mountedVolumes.contains { $0.mountPoint == "/" || $0.mountPoint == "/System/Volumes/Data" }
    }

    /// Engedélyezhető-e ezen a lemezen adatvesztéssel járó művelet (soha a belső vagy a futó rendszert hordozó lemezen).
    var allowsDestructive: Bool { !isInternal && writable && !isSynthesized && !hostsRunningSystem }

    /// A lemez összes (bármilyen mélyen lévő) csatolt kötete.
    var mountedVolumes: [DiskNode] {
        var out: [DiskNode] = []
        func walk(_ n: DiskNode) {
            if n.mountPoint != nil { out.append(n) }
            n.children.forEach(walk)
        }
        children.forEach(walk)
        if isWhole, mountPoint != nil { out.insert(self, at: 0) }
        return out
    }
}

/// A rendszer lemezeinek felderítése az IORegistry és a DiskArbitration alapján.
/// Szándékosan nem a `diskutil info`-t használja: az megnyitja az eszközt, és hibás kártyán beragadhat.
enum DiskInventory {
    private static let session: DASession? = DASessionCreate(kCFAllocatorDefault)
    /// A DiskArbitration-munkamenet nem többszálú: a felület és a futó művelet egyszerre is lekérdezhet.
    private static let sessionLock = NSLock()

    static func scan() -> [DiskNode] {
        var flat: [String: DiskNode] = [:]
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMedia"), &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        while true {
            let entry = IOIteratorNext(iter)
            if entry == 0 { break }
            defer { IOObjectRelease(entry) }
            var unmanaged: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = unmanaged?.takeRetainedValue() as? [String: Any],
                  let bsd = props["BSD Name"] as? String else { continue }
            let whole = (props["Whole"] as? Bool) ?? false
            let da = describe(bsd)
            let ancestor = ancestorMedia(of: entry)
            let proto = (da["DADeviceProtocol"] as? String) ?? ""
            let model = (da["DADeviceModel"] as? String) ?? ""
            let mount = (da["DAVolumePath"] as? URL)?.path
            var node = DiskNode(
                bsdName: bsd,
                isWhole: whole,
                size: (props["Size"] as? NSNumber)?.uint64Value ?? 0,
                blockSize: (props["Preferred Block Size"] as? NSNumber)?.intValue ?? 512,
                content: (props["Content"] as? String) ?? "",
                mediaName: (da["DAMediaName"] as? String) ?? "",
                vendor: (da["DADeviceVendor"] as? String) ?? "",
                model: model,
                revision: (da["DADeviceRevision"] as? String) ?? "",
                busProtocol: proto,
                // Ha a rendszer nem mondja meg, belsőnek vesszük: így ismeretlen lemezen nem indul adatvesztő művelet.
                isInternal: (da["DADeviceInternal"] as? Bool) ?? !(proto == "Virtual Interface" || model == "Disk Image"),
                removable: (props["Removable"] as? Bool) ?? false,
                ejectable: (props["Ejectable"] as? Bool) ?? false,
                writable: (props["Writable"] as? Bool) ?? false,
                isDiskImage: proto == "Virtual Interface" || model == "Disk Image",
                isSynthesized: whole && ancestor != nil,
                physicalStore: whole ? ancestor : nil,
                partitionOffset: (props["Base"] as? NSNumber)?.uint64Value,
                volumeName: da["DAVolumeName"] as? String,
                volumeKind: da["DAVolumeKind"] as? String,
                volumeType: da["DAVolumeType"] as? String,
                mountPoint: mount,
                volumeUUID: uuidString(da["DAVolumeUUID"]),
                mediaUUID: uuidString(da["DAMediaUUID"]),
                mountable: (da["DAVolumeMountable"] as? Bool) ?? false
            )
            if let mount {
                var s = statfs()
                if statfs(mount, &s) == 0 {
                    node.totalBytes = UInt64(s.f_blocks) * UInt64(s.f_bsize)
                    node.freeBytes = UInt64(s.f_bavail) * UInt64(s.f_bsize)
                }
            }
            flat[bsd] = node
        }
        return buildTree(flat)
    }

    private static func buildTree(_ flat: [String: DiskNode]) -> [DiskNode] {
        // Pillanatképek (disk3s1s1): a csatolási pontjukat a szülő kötet örökli, külön nem jelennek meg.
        var nodes = flat
        for (name, n) in flat where !n.isWhole {
            let rest = name.dropFirst(4)
            let parts = rest.split(separator: "s")
            guard parts.count >= 3 else { continue }
            let parent = "disk\(parts[0])s\(parts[1])"
            if var p = nodes[parent], p.mountPoint == nil, let mp = n.mountPoint {
                p.mountPoint = mp
                p.totalBytes = n.totalBytes
                p.freeBytes = n.freeBytes
                if p.volumeName == nil { p.volumeName = n.volumeName }
                nodes[parent] = p
            }
            nodes.removeValue(forKey: name)
        }

        func partitions(of whole: String) -> [DiskNode] {
            nodes.values.filter { !$0.isWhole && $0.wholeName == whole }.sorted { $0.partitionIndex < $1.partitionIndex }
        }

        var containersByStore: [String: DiskNode] = [:]
        for n in nodes.values where n.isWhole && n.isSynthesized {
            if let store = n.physicalStore { containersByStore[store] = n }
        }

        var top: [DiskNode] = []
        for var whole in nodes.values.filter({ $0.isWhole && !$0.isSynthesized }).sorted(by: { $0.diskNumber < $1.diskNumber }) {
            var parts = partitions(of: whole.bsdName)
            for i in parts.indices {
                if let container = containersByStore[parts[i].bsdName] {
                    parts[i].containerName = container.bsdName
                    parts[i].children = partitions(of: container.bsdName).map {
                        var v = $0
                        v.isInternal = whole.isInternal
                        v.isDiskImage = whole.isDiskImage
                        return v
                    }
                    containersByStore.removeValue(forKey: parts[i].bsdName)
                }
                parts[i].isInternal = whole.isInternal
                parts[i].isDiskImage = whole.isDiskImage
            }
            // Teljes lemezen közvetlenül lévő APFS-tároló (partíciós térkép nélkül).
            if let container = containersByStore[whole.bsdName] {
                whole.containerName = container.bsdName
                parts.append(contentsOf: partitions(of: container.bsdName).map {
                    var v = $0
                    v.isInternal = whole.isInternal
                    v.isDiskImage = whole.isDiskImage
                    return v
                })
                containersByStore.removeValue(forKey: whole.bsdName)
            }
            whole.children = parts
            top.append(whole)
        }
        // Árván maradt tárolók (pl. több hordozós): külön tételként.
        for var c in containersByStore.values.sorted(by: { $0.diskNumber < $1.diskNumber }) {
            c.children = partitions(of: c.bsdName)
            top.append(c)
        }
        return top
    }

    /// Egy csomópont megkeresése a fában BSD név alapján.
    static func find(_ bsd: String, in nodes: [DiskNode]) -> DiskNode? {
        for n in nodes {
            if n.bsdName == bsd { return n }
            if let f = find(bsd, in: n.children) { return f }
        }
        return nil
    }

    /// A csomópontot tartalmazó legfelső (fizikai) lemez.
    static func topLevel(containing bsd: String, in nodes: [DiskNode]) -> DiskNode? {
        nodes.first { $0.bsdName == bsd || find(bsd, in: $0.children) != nil }
    }

    static func describe(_ bsd: String) -> [String: Any] {
        guard let session else { return [:] }
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsd),
              let d = DADiskCopyDescription(disk) as? [String: Any] else { return [:] }
        return d
    }

    private static func uuidString(_ value: Any?) -> String? {
        guard let value else { return nil }
        let ref = value as CFTypeRef
        guard CFGetTypeID(ref) == CFUUIDGetTypeID() else { return nil }
        return CFUUIDCreateString(kCFAllocatorDefault, (ref as! CFUUID)) as String?
    }

    /// A regisztrációs fában felfelé haladva az első IOMedia ős BSD neve (partíciónál a teljes lemez,
    /// szintetizált APFS-tárolónál a hordozó partíció, fizikai lemeznél nincs).
    private static func ancestorMedia(of entry: io_registry_entry_t) -> String? {
        var current = entry
        IOObjectRetain(current)
        defer { IOObjectRelease(current) }
        for _ in 0..<10 {
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS else { return nil }
            IOObjectRelease(current)
            current = parent
            if IOObjectConformsTo(parent, "IOMedia") != 0 {
                return IORegistryEntryCreateCFProperty(parent, "BSD Name" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
            }
        }
        return nil
    }
}

/// Értesítés a lemezek megjelenéséről / eltűnéséről / változásáról (a felület ebből frissít).
final class DiskWatcher {
    static let changed = Notification.Name("DiskToolsDisksChanged")
    private var session: DASession?

    func start() {
        guard session == nil, let s = DASessionCreate(kCFAllocatorDefault) else { return }
        session = s
        let appeared: DADiskAppearedCallback = { _, _ in
            NotificationCenter.default.post(name: DiskWatcher.changed, object: nil)
        }
        let disappeared: DADiskDisappearedCallback = { _, _ in
            NotificationCenter.default.post(name: DiskWatcher.changed, object: nil)
        }
        let described: DADiskDescriptionChangedCallback = { _, _, _ in
            NotificationCenter.default.post(name: DiskWatcher.changed, object: nil)
        }
        DARegisterDiskAppearedCallback(s, nil, appeared, nil)
        DARegisterDiskDisappearedCallback(s, nil, disappeared, nil)
        DARegisterDiskDescriptionChangedCallback(s, nil, nil, described, nil)
        DASessionScheduleWithRunLoop(s, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }
}
