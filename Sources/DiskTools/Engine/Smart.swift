import Foundation

/// Meghajtó-állapot (SMART) a smartctl program JSON kimenetéből.
struct SmartInfo {
    struct Attribute: Identifiable {
        let id: Int
        let name: String
        let value: Int
        let worst: Int
        let threshold: Int
        let raw: String
        var failing: Bool { threshold > 0 && value <= threshold }
    }

    var toolAvailable = true
    var supported = false
    var passed: Bool?
    var rows: [(String, String)] = []
    var attributes: [Attribute] = []
    var message: String?
    var wearPercent: Double?           // elhasználtság (SSD), 0…100
    var temperature: Int?
    var date = Date()
}

enum Smart {
    static var toolPath: String? {
        ["/opt/homebrew/bin/smartctl", "/usr/local/bin/smartctl", "/opt/homebrew/sbin/smartctl", "/usr/local/sbin/smartctl"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func query(_ wholeBSD: String) -> SmartInfo {
        var info = SmartInfo()
        guard let tool = toolPath else {
            info.toolAvailable = false
            info.message = L("A részletes állapotlekérdezéshez a smartmontools csomag kell. Telepítés a Terminálban: brew install smartmontools")
            return info
        }
        let r = Shell.run(tool, ["-a", "-j", wholeBSD], timeout: 25)
        guard !r.timedOut, let root = (try? JSONSerialization.jsonObject(with: r.stdout)) as? [String: Any] else {
            info.message = r.timedOut ? L("Az eszköz nem válaszolt a lekérdezésre.") : L("A lekérdezés nem adott értelmezhető választ.")
            return info
        }
        return parse(root)
    }

    static func parse(_ root: [String: Any]) -> SmartInfo {
        var info = SmartInfo()
        func int(_ any: Any?) -> Int? { (any as? NSNumber)?.intValue }
        func dict(_ key: String) -> [String: Any]? { root[key] as? [String: Any] }

        if let status = dict("smart_status"), let passed = status["passed"] as? Bool {
            info.passed = passed
            info.supported = true
        }
        let nvme = dict("nvme_smart_health_information_log")
        let ata = (dict("ata_smart_attributes")?["table"] as? [[String: Any]]) ?? []
        if nvme != nil || !ata.isEmpty { info.supported = true }

        if !info.supported {
            let messages = ((dict("smartctl")?["messages"] as? [[String: Any]]) ?? []).compactMap { $0["string"] as? String }
            info.message = L("Ez az eszköz nem ad SMART-adatot. SD-kártyáknál, pendrive-oknál és sok USB-házas lemeznél ez a megszokott.")
                + (messages.isEmpty ? "" : "\n(\(messages.joined(separator: " ")))")
            return info
        }

        var rows: [(String, String)] = []
        if let passed = info.passed { rows.append((L("Önellenőrzés"), passed ? L("Megfelelt") : L("HIBÁT JELEZ"))) }
        if let model = root["model_name"] as? String { rows.append((L("Modell"), model)) }
        if let fw = root["firmware_version"] as? String { rows.append(("Firmware", fw)) }
        if let serial = root["serial_number"] as? String { rows.append((L("Sorozatszám"), serial)) }
        if let t = int(dict("temperature")?["current"]) {
            info.temperature = t
            rows.append((L("Hőmérséklet"), "\(t) °C"))
        }
        if let hours = int(dict("power_on_time")?["hours"]) {
            rows.append((L("Üzemidő"), L("\(hours) óra (\(Fmt.num(Double(hours) / 24, 0)) nap)")))
        }
        if let cycles = int(root["power_cycle_count"]) { rows.append((L("Bekapcsolások"), "\(cycles)")) }
        if let rate = int(root["rotation_rate"]), rate > 0 { rows.append((L("Fordulatszám"), L("\(rate)/perc"))) }

        if let nvme {
            if let used = int(nvme["percentage_used"]) {
                info.wearPercent = Double(used)
            }
            if let spare = int(nvme["available_spare"]) {
                rows.append((L("Tartalék blokkok"), "\(spare) %" + (int(nvme["available_spare_threshold"]).map { L(" (küszöb: \($0) %)") } ?? "")))
            }
            // Egy adategység = 1000 × 512 bájt.
            if let written = (nvme["data_units_written"] as? NSNumber)?.doubleValue {
                rows.append((L("Összesen kiírva"), Fmt.bytes(UInt64(written * 512_000))))
            }
            if let read = (nvme["data_units_read"] as? NSNumber)?.doubleValue {
                rows.append((L("Összesen beolvasva"), Fmt.bytes(UInt64(read * 512_000))))
            }
            if let errors = int(nvme["media_errors"]) { rows.append((L("Adathordozó-hibák"), "\(errors)")) }
            if let unsafe = int(nvme["unsafe_shutdowns"]) { rows.append((L("Szabálytalan leállások"), "\(unsafe)")) }
            if let warning = int(nvme["critical_warning"]), warning != 0 { rows.append((L("Kritikus figyelmeztetés"), L("kód: \(warning)"))) }
        }

        for entry in ata {
            guard let id = int(entry["id"]) else { continue }
            let raw = (entry["raw"] as? [String: Any])?["string"] as? String ?? ""
            info.attributes.append(SmartInfo.Attribute(id: id, name: (entry["name"] as? String ?? "").replacingOccurrences(of: "_", with: " "),
                                                       value: int(entry["value"]) ?? 0, worst: int(entry["worst"]) ?? 0,
                                                       threshold: int(entry["thresh"]) ?? 0, raw: raw))
        }
        // A legfontosabb ATA-jellemzők kiemelése.
        func rawValue(_ id: Int) -> String? { info.attributes.first { $0.id == id }?.raw }
        if let v = rawValue(5) { rows.append((L("Áthelyezett szektorok"), v)) }
        if let v = rawValue(197) { rows.append((L("Függőben lévő szektorok"), v)) }
        if let v = rawValue(198) { rows.append((L("Javíthatatlan szektorok"), v)) }
        info.rows = rows
        return info
    }
}
