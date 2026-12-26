import Foundation

struct DiskIOError: Error, CustomStringConvertible {
    let writing: Bool
    let offset: UInt64
    let code: Int32

    var description: String {
        "\(writing ? "Írási" : "Olvasási") hiba \(Fmt.bytes(offset))-nál: \(String(cString: strerror(code)))"
    }
    /// Az eszköz eltűnt (kihúzták / lecsatlakozott) – nincs értelme folytatni.
    var deviceGone: Bool { code == ENXIO || code == ENODEV || code == EBADF }
}

/// Blokkeszköz-absztrakció: valódi nyers eszköz, sima fájl vagy (önteszthez) szimulált hamis flash.
protocol BlockDevice: AnyObject {
    var size: UInt64 { get }
    var blockSize: Int { get }
    var label: String { get }
    func read(at offset: UInt64, into buffer: UnsafeMutableRawPointer, count: Int) throws
    func write(at offset: UInt64, from buffer: UnsafeRawPointer, count: Int) throws
    func flush()
}

/// Fájlleíróra épülő eszköz (/dev/rdiskN vagy közönséges fájl).
final class FDBlockDevice: BlockDevice {
    private(set) var fd: Int32
    let size: UInt64
    let blockSize: Int
    let label: String
    let isRawDevice: Bool
    /// Történt-e írási kísérlet az eszközre (ha nem, a lemez tartalma biztosan változatlan).
    private(set) var didWrite = false

    init(fd: Int32, size: UInt64, blockSize: Int, label: String, isRawDevice: Bool) {
        self.fd = fd
        self.size = size
        self.blockSize = blockSize
        self.label = label
        self.isRawDevice = isRawDevice
    }

    deinit { close() }

    /// Az eszköz lezárása (többször is hívható).
    func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    func read(at offset: UInt64, into buffer: UnsafeMutableRawPointer, count: Int) throws {
        var done = 0
        while done < count {
            let r = pread(fd, buffer + done, count - done, off_t(offset) + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                throw DiskIOError(writing: false, offset: offset + UInt64(done), code: errno)
            }
            if r == 0 { throw DiskIOError(writing: false, offset: offset + UInt64(done), code: EIO) }
            done += r
        }
    }

    func write(at offset: UInt64, from buffer: UnsafeRawPointer, count: Int) throws {
        didWrite = true
        var done = 0
        while done < count {
            let r = pwrite(fd, buffer + done, count - done, off_t(offset) + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                throw DiskIOError(writing: true, offset: offset + UInt64(done), code: errno)
            }
            if r == 0 { throw DiskIOError(writing: true, offset: offset + UInt64(done), code: EIO) }
            done += r
        }
    }

    func flush() {
        if isRawDevice {
            _ = ioctl(fd, 0x2000_6416)   // DKIOCSYNCHRONIZECACHE
        } else {
            _ = fcntl(fd, F_FULLFSYNC)
        }
    }
}

/// Szimulált flash-tároló az önteszthez: valódi vagy többféleképpen „hamisított” kapacitással.
final class SimulatedFlash: BlockDevice {
    enum Mode {
        case genuine
        /// A valós méret feletti írás elvész, az olvasás kitöltő bájtot ad.
        case limbo
        /// A cím a megadott modulussal körbefordul (a felső címbiteket figyelmen kívül hagyja a vezérlő).
        case wrap(UInt64)
    }

    let size: UInt64
    let real: UInt64
    let mode: Mode
    let blockSize = 512
    let label: String
    var limboFill: UInt8 = 0xFF
    /// Írási gyorsítótár-szimuláció: az utolsó ennyi bájtnyi írás (bármilyen címre) még visszaolvasható,
    /// akkor is, ha a tárolóba valójában nem került be.
    var cacheBytes = 0
    /// Hibás (visszaolvasáskor sérült adatot adó) tartományok.
    var badRanges: [Range<UInt64>] = []
    /// I/O hibát adó tartományok.
    var errorRanges: [Range<UInt64>] = []
    private(set) var bytesWritten: UInt64 = 0

    private let page = 65536
    private var pages: [UInt64: UnsafeMutableRawPointer] = [:]
    private var cache: [UInt64: UnsafeMutableRawPointer] = [:]
    private var cacheOrder: [UInt64] = []

    init(announced: UInt64, real: UInt64, mode: Mode, label: String = "szimulált") {
        self.size = announced
        self.real = real
        self.mode = mode
        self.label = label
    }

    deinit {
        pages.values.forEach { $0.deallocate() }
        cache.values.forEach { $0.deallocate() }
    }

    private func physical(_ logical: UInt64) -> UInt64? {
        switch mode {
        case .genuine: return logical
        case .limbo: return logical < real ? logical : nil
        case .wrap(let m):
            let p = logical % m
            return p < real ? p : nil
        }
    }

    private func intersects(_ ranges: [Range<UInt64>], _ o: UInt64, _ n: Int) -> Bool {
        ranges.contains { $0.overlaps(o..<(o + UInt64(n))) }
    }

    func read(at offset: UInt64, into buffer: UnsafeMutableRawPointer, count: Int) throws {
        guard offset + UInt64(count) <= size else { throw DiskIOError(writing: false, offset: offset, code: EIO) }
        if intersects(errorRanges, offset, count) { throw DiskIOError(writing: false, offset: offset, code: EIO) }
        var done = 0
        while done < count {
            let lo = offset + UInt64(done)
            let inPage = Int(lo % UInt64(page))
            let n = min(count - done, page - inPage)
            let dst = buffer + done
            let logicalPage = lo - UInt64(inPage)
            if let c = cache[logicalPage] {
                memcpy(dst, c + inPage, n)
            } else if let phys = physical(lo) {
                let pp = phys - (phys % UInt64(page))
                let off = Int(phys % UInt64(page))
                // A fizikai lap határán nem lógunk át: a tesztekben a modulus és a valós méret laphatárra esik.
                if let pg = pages[pp] {
                    memcpy(dst, pg + off, n)
                } else {
                    memset(dst, 0, n)
                }
            } else {
                memset(dst, Int32(limboFill), n)
            }
            if intersects(badRanges, lo, n) {
                let b = dst.assumingMemoryBound(to: UInt8.self)
                for i in stride(from: 0, to: n, by: 37) { b[i] ^= 0x5A }
            }
            done += n
        }
    }

    func write(at offset: UInt64, from buffer: UnsafeRawPointer, count: Int) throws {
        guard offset + UInt64(count) <= size else { throw DiskIOError(writing: true, offset: offset, code: EIO) }
        if intersects(errorRanges, offset, count) { throw DiskIOError(writing: true, offset: offset, code: EIO) }
        bytesWritten += UInt64(count)
        var done = 0
        while done < count {
            let lo = offset + UInt64(done)
            let inPage = Int(lo % UInt64(page))
            let n = min(count - done, page - inPage)
            let src = buffer + done
            let logicalPage = lo - UInt64(inPage)
            if let phys = physical(lo) {
                let pp = phys - (phys % UInt64(page))
                let off = Int(phys % UInt64(page))
                let pg: UnsafeMutableRawPointer
                if let existing = pages[pp] {
                    pg = existing
                } else {
                    pg = UnsafeMutableRawPointer.allocate(byteCount: page, alignment: 16)
                    memset(pg, 0, page)
                    pages[pp] = pg
                }
                memcpy(pg + off, src, n)
            }
            if cacheBytes > 0 {
                // Csak a teljes lapnyi írás kerül a gyorsítótárba; a részleges írás érvényteleníti a lapot.
                if let old = cache.removeValue(forKey: logicalPage) {
                    old.deallocate()
                    cacheOrder.removeAll { $0 == logicalPage }
                }
                if inPage == 0, n == page, cacheBytes >= page {
                    let c = UnsafeMutableRawPointer.allocate(byteCount: page, alignment: 16)
                    memcpy(c, src, n)
                    cache[logicalPage] = c
                    cacheOrder.append(logicalPage)
                    while cacheOrder.count * page > cacheBytes {
                        let evicted = cacheOrder.removeFirst()
                        cache.removeValue(forKey: evicted)?.deallocate()
                    }
                }
            }
            done += n
        }
    }

    func flush() {}
}
