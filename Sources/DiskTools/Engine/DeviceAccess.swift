import Foundation

/// Egy lemez kizárólagos használatának jelzése a DiskTools példányai között
/// (hogy a telepített és a fejlesztői példány ne dolgozzon egyszerre ugyanazon a lemezen).
final class DeviceLock {
    private let fd: Int32
    private let path: String

    private init(fd: Int32, path: String) {
        self.fd = fd
        self.path = path
    }

    static func acquire(_ wholeBSD: String) -> DeviceLock? {
        let path = "/tmp/hu.szotyi.disktools.\(wholeBSD).lock"
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard fd >= 0 else { return nil }
        _ = fchmod(fd, 0o666)
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        return DeviceLock(fd: fd, path: path)
    }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }
}

enum DeviceAccess {
    /// Nyers eszköz (vagy teszteléshez közönséges fájl) megnyitása.
    /// Ha a közvetlen megnyitás jogosultság híján nem megy, a rendszer hitelesítő ablakán keresztül
    /// (authopen) kér fájlleírót – a program maga nem fut rendszergazdaként.
    static func open(target: String, writable: Bool) throws -> FDBlockDevice {
        let isDevice = target.hasPrefix("disk") || target.hasPrefix("/dev/")
        let path: String
        if target.hasPrefix("/dev/") {
            path = target
        } else if target.hasPrefix("disk") {
            path = "/dev/r" + target
        } else {
            path = target
        }
        let flags: Int32 = writable ? O_RDWR : O_RDONLY
        var fd = Darwin.open(path, flags)
        if fd < 0 {
            let e = errno
            if isDevice, e == EACCES || e == EPERM {
                fd = try authopen(path: path, flags: flags)
            } else if e == EBUSY {
                throw JobError(L("Az eszköz foglalt (\(path)). Válaszd le a rajta lévő köteteket, és zárd be az azokat használó programokat."))
            } else if e == ENOENT {
                throw JobError(L("Az eszköz nem található (\(path)). Lehet, hogy kihúzták."))
            } else {
                throw JobError(L("Nem nyitható meg: \(path) – \(String(cString: strerror(e)))"))
            }
        }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            close(fd)
            throw JobError(L("Nem kérdezhető le az eszköz állapota: \(path)"))
        }
        let type = st.st_mode & S_IFMT
        if type == S_IFCHR || type == S_IFBLK {
            var blockSize: UInt32 = 0
            var blockCount: UInt64 = 0
            // DKIOCGETBLOCKSIZE, DKIOCGETBLOCKCOUNT
            guard ioctl(fd, 0x4004_6418, &blockSize) == 0, ioctl(fd, 0x4008_6419, &blockCount) == 0, blockSize > 0 else {
                close(fd)
                throw JobError(L("Nem kérdezhető le az eszköz mérete: \(path)"))
            }
            return FDBlockDevice(fd: fd, size: UInt64(blockSize) * blockCount, blockSize: Int(blockSize),
                                 label: path, isRawDevice: true)
        }
        _ = fcntl(fd, F_NOCACHE, 1)
        let size = UInt64(st.st_size) / 512 * 512
        return FDBlockDevice(fd: fd, size: size, blockSize: 512, label: path, isRawDevice: false)
    }

    /// Megnyitás az /usr/libexec/authopen segítségével: a rendszer jelszót (vagy Touch ID-t) kér,
    /// majd a megnyitott fájlleírót egy socketen adja át.
    private static func authopen(path: String, flags: Int32) throws -> Int32 {
        var sv: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) == 0 else {
            throw JobError(L("Nem hozható létre a hitelesítéshez szükséges csatorna."))
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        p.arguments = ["-stdoutpipe", "-o", String(flags), path]
        p.standardOutput = FileHandle(fileDescriptor: sv[1], closeOnDealloc: false)
        p.standardInput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
        } catch {
            close(sv[0]); close(sv[1])
            throw JobError(L("A rendszer hitelesítő segédprogramja nem indítható."))
        }
        close(sv[1])

        var received: Int32 = -1
        var data = [UInt8](repeating: 0, count: 16)
        var control = [UInt8](repeating: 0, count: 64)
        data.withUnsafeMutableBytes { d in
            control.withUnsafeMutableBytes { c in
                var iov = iovec(iov_base: d.baseAddress, iov_len: d.count)
                withUnsafeMutablePointer(to: &iov) { iovp in
                    var msg = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: iovp, msg_iovlen: 1,
                                     msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    var r: Int
                    repeat { r = recvmsg(sv[0], &msg, 0) } while r < 0 && errno == EINTR
                    let headerSize = MemoryLayout<cmsghdr>.size
                    if r >= 0, Int(msg.msg_controllen) >= headerSize + MemoryLayout<Int32>.size {
                        let hdr = c.baseAddress!.assumingMemoryBound(to: cmsghdr.self).pointee
                        if hdr.cmsg_level == SOL_SOCKET, hdr.cmsg_type == SCM_RIGHTS {
                            received = c.load(fromByteOffset: headerSize, as: Int32.self)
                        }
                    }
                }
            }
        }
        close(sv[0])
        p.waitUntilExit()
        guard received >= 0 else {
            throw JobError(L("A hitelesítés nem sikerült vagy megszakították – rendszergazdai jóváhagyás nélkül a nyers eszköz nem érhető el."))
        }
        return received
    }

    /// A lemez összes kötetének leválasztása (a nyers íráshoz szükséges).
    static func unmountDisk(_ whole: String, force: Bool = false) throws {
        var args = ["unmountDisk"]
        if force { args.append("force") }
        args.append(whole)
        let r = Shell.diskutil(args, timeout: 90)
        if !r.ok {
            throw JobError(L("A lemez köteteit nem sikerült leválasztani: \(r.message)"))
        }
    }

    @discardableResult
    static func mountDisk(_ whole: String) -> Bool {
        Shell.diskutil(["mountDisk", whole], timeout: 90).ok
    }
}

/// Nyers eszközön futó művelet kerete: zárolás, leválasztás, megnyitás, majd visszacsatolás.
enum RawSession {
    /// `unmount`: a kötetek leválasztása a művelet idejére (alapból csak íráskor).
    /// `lock`: a hívó már meglévő zárolása, ha a művelet után még dolgozik a lemezen.
    static func run<T>(wholeBSD: String, writable: Bool, remountAfter: Bool, unmount: Bool? = nil, lock held: DeviceLock? = nil,
                       sink: JobSink, body: (FDBlockDevice) throws -> T) throws -> T {
        guard let lock = held ?? DeviceLock.acquire(wholeBSD) else {
            throw JobError(L("Ezen a lemezen (\(wholeBSD)) éppen egy másik DiskTools-művelet fut."))
        }
        defer { withExtendedLifetime(lock) {} }
        let detach = unmount ?? writable
        if detach {
            sink(.log(L("Kötetek leválasztása…")))
            do {
                try DeviceAccess.unmountDisk(wholeBSD)
            } catch {
                // Ha csak a kötetek egy része vált le, a többi se maradjon úgy.
                DeviceAccess.mountDisk(wholeBSD)
                throw error
            }
        }
        let outcome: Result<T, Error>
        var didWrite = false
        do {
            sink(.log(L("Eszköz megnyitása (ha a rendszer jelszót kér, add meg)…")))
            let device = try DeviceAccess.open(target: wholeBSD, writable: writable)
            defer {
                didWrite = device.didWrite
                if didWrite { device.flush() }
                device.close()
            }
            outcome = .success(try body(device))
        } catch {
            outcome = .failure(error)
        }
        // Az eszköz ekkorra biztosan le van zárva; csak ezután csatolunk vissza.
        // Ha írás nem történt (pl. elutasított jelszókérés), a kötetek mindenképp visszakerülnek.
        if detach && (remountAfter || !didWrite) {
            sink(.log(L("Kötetek visszacsatolása…")))
            DeviceAccess.mountDisk(wholeBSD)
        }
        return try outcome.get()
    }
}
