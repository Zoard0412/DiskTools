import Foundation

/// A felület és a parancssor közös műveleti rétege: biztonsági ellenőrzés + a tesztek teljes lefolyása.
enum Operations {
    /// Újraolvassa a lemezlistát, és ellenőrzi, hogy a kiválasztott lemez még ugyanaz-e
    /// (a lemezszámok kihúzás/visszadugás után megváltozhatnak).
    static func verifyIdentity(_ disk: DiskNode) throws -> DiskNode {
        let now = DiskInventory.scan()
        guard let current = DiskInventory.find(disk.bsdName, in: now) else {
            throw JobError(L("A lemez (\(disk.bsdName)) már nem található – lehet, hogy kihúzták."))
        }
        guard current.size == disk.size, current.mediaName == disk.mediaName, current.isWhole == disk.isWhole else {
            throw JobError(L("A(z) \(disk.bsdName) azonosító alatt már másik lemez van. Frissítsd a listát, és válaszd ki újra."))
        }
        return current
    }

    static func requireWritableTarget(_ disk: DiskNode) throws {
        guard disk.isWhole, !disk.isSynthesized else {
            throw JobError(L("Ez a művelet csak teljes fizikai lemezen futtatható."))
        }
        guard !disk.isInternal else {
            throw JobError(L("Biztonsági okból a belső lemezeken nem végezhető nyers írással járó művelet."))
        }
        guard !disk.hostsRunningSystem else {
            throw JobError(L("Erről a lemezről fut a rendszer, ezért nem végezhető rajta nyers írással járó művelet."))
        }
        guard disk.writable else {
            throw JobError(L("A lemez írásvédett."))
        }
    }

    /// Gyors kapacitás-ellenőrzés (az adatok megmaradnak).
    static func quickProbe(disk: DiskNode, control: JobControl, sink: @escaping JobSink) throws -> ProbeResult {
        let d = try verifyIdentity(disk)
        try requireWritableTarget(d)
        return try RawSession.run(wholeBSD: d.bsdName, writable: true, remountAfter: true, sink: sink) { device in
            try CapacityProbe.run(device: device, control: control, sink: sink)
        }
    }

    struct FormatPlan {
        var fileSystem: FileSystemChoice
        var name: String
        var scheme: PartitionScheme?          // nil = a lemezhez ajánlott térkép

        func scheme(for disk: DiskNode) -> PartitionScheme {
            scheme ?? DiskOps.recommendedScheme(size: disk.size, removable: disk.removable, fileSystem: fileSystem)
        }
    }

    /// Mi lett a felülíró művelet utáni újraformázással.
    enum Reformat {
        case notRequested
        case done(String)
        case failed(String)
    }

    /// A lemez tartalmát felülíró nyers művelet, utána – megszakítás esetén is – a kért újraformázás, végig egyetlen
    /// zárolás alatt. Ha a művelet el sem jutott az írásig (elutasított jelszókérés, foglalt kötet), a lemezhez nem
    /// nyúlunk: ilyenkor formázni sem szabad.
    static func overwrite<T>(_ d: DiskNode, formatAfter plan: FormatPlan?, sink: @escaping JobSink,
                             body: (BlockDevice) throws -> T) throws -> (value: T, reformat: Reformat) {
        guard let lock = DeviceLock.acquire(d.bsdName) else {
            throw JobError(L("Ezen a lemezen (\(d.bsdName)) éppen egy másik DiskTools-művelet fut."))
        }
        defer { withExtendedLifetime(lock) {} }
        var touched = false
        let outcome: Result<T, Error>
        do {
            outcome = .success(try RawSession.run(wholeBSD: d.bsdName, writable: true, remountAfter: false, lock: lock, sink: sink) { device in
                defer { touched = device.didWrite }
                return try body(device)
            })
        } catch {
            outcome = .failure(error)
        }
        guard touched else { return (try outcome.get(), .notRequested) }

        var reformat = Reformat.notRequested
        if let plan {
            sink(.progress(JobProgress(phase: L("Lemez újraformázása (\(plan.fileSystem.title))"), fraction: 1)))
            do {
                // Időközben ki is cserélhették a lemezt: csak ugyanazt formázzuk.
                let now = try verifyIdentity(d)
                try DiskOps.eraseDisk(whole: now.bsdName, fileSystem: plan.fileSystem, name: plan.name, scheme: plan.scheme(for: now), sink: sink)
                reformat = .done(L("A lemez újraformázva: \(plan.fileSystem.title), „\(plan.fileSystem.sanitizedName(plan.name))”."))
            } catch {
                reformat = .failed(L("Az újraformázás nem sikerült (\(error)) – a Partíciók fülön formázhatod meg a lemezt."))
            }
        }
        switch outcome {
        case .success(let value):
            return (value, reformat)
        case .failure(let error):
            guard error is JobCancelled else { throw error }
            let state: String
            switch reformat {
            case .done(let s): state = s
            case .failed(let s): state = s
            case .notRequested: state = L("Használat előtt formázni kell.")
            }
            throw JobCancelled(note: L("A lemez tartalma a megszakításig részben már felülíródott. ") + state)
        }
    }

    /// Teljes felületteszt (minden adat törlődik). A végén – megszakítás esetén is – újraformázza a lemezt,
    /// ha kértük, hogy használható állapotban maradjon.
    static func fullTest(disk: DiskNode, formatAfter: FormatPlan?, control: JobControl, sink: @escaping JobSink) throws -> SurfaceResult {
        let d = try verifyIdentity(disk)
        try requireWritableTarget(d)
        if let formatAfter { try DiskOps.validateSize(formatAfter.fileSystem, d.size) }
        let run = try overwrite(d, formatAfter: formatAfter, sink: sink) { device in
            try SurfaceTest.writeVerify(device: device, control: control, sink: sink)
        }
        var result = run.value
        switch run.reformat {
        case .done(let s): sink(.log(s))
        case .failed(let s): sink(.log(s)); result.notes.append(s)
        case .notRequested: break
        }
        sink(.progress(JobProgress(phase: L("Kész"), fraction: 1)))
        return result
    }

    /// Csak olvasó felületvizsgálat.
    static func readScan(disk: DiskNode, control: JobControl, sink: @escaping JobSink) throws -> SurfaceResult {
        let d = try verifyIdentity(disk)
        return try RawSession.run(wholeBSD: d.bsdName, writable: false, remountAfter: false, sink: sink) { device in
            try SurfaceTest.readScan(device: device, control: control, sink: sink)
        }
    }

    /// Fájlalapú kapacitásteszt egy csatolt köteten.
    static func fileTest(volume: DiskNode, limitBytes: UInt64?, control: JobControl, sink: @escaping JobSink) throws -> FileFillResult {
        let v = try verifyIdentity(volume)
        guard let mount = v.mountPoint else { throw JobError(L("A kötet nincs csatolva.")) }
        guard let lock = DeviceLock.acquire(v.wholeName) else {
            throw JobError(L("Ezen a lemezen (\(v.wholeName)) éppen egy másik DiskTools-művelet fut."))
        }
        defer { withExtendedLifetime(lock) {} }
        // A rendszerkötetet nem választjuk le; ott a gyorsítótár megkerülésére hagyatkozunk.
        let canRemount = !v.isInternal && mount != "/" && !mount.hasPrefix("/System")
        return try FileFillTest.run(volumePath: mount, bsdName: v.bsdName, limitBytes: limitBytes, remount: canRemount,
                                    control: control, sink: sink)
    }

    /// Sebességteszt kötetre (ideiglenes fájllal).
    static func speedFile(volume: DiskNode, sizeBytes: UInt64, control: JobControl, sink: @escaping JobSink) throws -> SpeedResult {
        let v = try verifyIdentity(volume)
        guard let mount = v.mountPoint else { throw JobError(L("A kötet nincs csatolva.")) }
        guard let lock = DeviceLock.acquire(v.wholeName) else {
            throw JobError(L("Ezen a lemezen (\(v.wholeName)) éppen egy másik DiskTools-művelet fut."))
        }
        defer { withExtendedLifetime(lock) {} }
        return try SpeedTest.runFile(volumePath: mount, sizeBytes: sizeBytes, control: control, sink: sink)
    }

    /// Sebességteszt nyers eszközre. Írással együtt csak külső lemezen (helyben újraírás, az adatok megmaradnak).
    static func speedRaw(disk: DiskNode, withWrite: Bool, control: JobControl, sink: @escaping JobSink) throws -> SpeedResult {
        let d = try verifyIdentity(disk)
        if withWrite { try requireWritableTarget(d) }
        return try RawSession.run(wholeBSD: d.bsdName, writable: withWrite, remountAfter: withWrite, sink: sink) { device in
            try SpeedTest.runRaw(device: device, withWrite: withWrite, control: control, sink: sink)
        }
    }
}
