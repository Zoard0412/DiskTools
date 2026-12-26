import Foundation

/// Megszakítás jelzése a futó műveletnek.
final class JobControl: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    func check() throws {
        if isCancelled { throw JobCancelled() }
    }
}

/// A felhasználó megszakította a műveletet. A `note` a lemez állapotáról ad tájékoztatást, ha az nem változatlan.
struct JobCancelled: Error {
    var note: String?
}

/// Megjeleníthető hiba (magyar szöveggel).
struct JobError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

struct JobProgress {
    var phase: String
    var fraction: Double          // 0…1 a teljes műveletre
    var done: UInt64 = 0
    var total: UInt64 = 0
    var speed: Double = 0         // pillanatnyi, bájt/mp
    var eta: TimeInterval? = nil  // a teljes műveletből hátralévő becsült idő
}

struct SpeedSample: Identifiable, Hashable {
    let x: Double        // pozíció bájtban vagy idő másodpercben
    let speed: Double    // bájt/mp
    var id: Double { x }
}

struct ProbeSample: Identifiable, Hashable {
    enum State: Hashable {
        case pending, ok, alias(UInt64), empty, corrupt, ioError
    }
    let offset: UInt64
    var state: State
    var id: UInt64 { offset }
    var isBad: Bool {
        switch state {
        case .pending, .ok: return false
        default: return true
        }
    }
}

enum JobEvent {
    case progress(JobProgress)
    case log(String)
    case probeSamples([ProbeSample])
    case speedSample(series: String, SpeedSample)
    case cell(index: Int, state: UInt8)
    case partial(key: String, value: Double)
    /// Melyik mérés fut éppen (nyelvfüggetlen kulcs, pl. „seqRead”).
    case stage(String)
}

typealias JobSink = (JobEvent) -> Void

/// Felületi térkép cellaállapotai.
enum CellState {
    static let untested: UInt8 = 0
    static let written: UInt8 = 1
    static let ok: UInt8 = 2
    static let bad: UInt8 = 3
    static let ioError: UInt8 = 4
}

/// Haladás- és sebességmérő: ritkítva küld állapotot, csúszóablakos pillanatnyi sebességgel.
final class Meter {
    let total: UInt64
    private(set) var done: UInt64 = 0
    private let sink: JobSink
    private let phase: String
    private let base: Double
    private let span: Double
    /// A teljes művelet hátralévő részéhez (a fázis utáni munkához) becsült szorzó a fázis idejére vetítve.
    private let remainingFactor: Double
    private let start = monotonicNow()
    private var lastEmit = 0.0
    private var window: [(t: Double, bytes: UInt64)] = []

    init(total: UInt64, phase: String, base: Double, span: Double, remainingFactor: Double = 0, sink: @escaping JobSink) {
        self.total = max(total, 1)
        self.phase = phase
        self.base = base
        self.span = span
        self.remainingFactor = remainingFactor
        self.sink = sink
        emit(force: true)
    }

    var elapsed: Double { monotonicNow() - start }
    var average: Double { elapsed > 0 ? Double(done) / elapsed : 0 }

    func add(_ bytes: Int) {
        done += UInt64(bytes)
        emit(force: false)
    }

    func finish() { emit(force: true) }

    private func emit(force: Bool) {
        let now = monotonicNow()
        guard force || now - lastEmit >= 0.12 else { return }
        lastEmit = now
        window.append((now, done))
        while window.count > 2, now - window[0].t > 2.5 { window.removeFirst() }
        var inst = 0.0
        if let first = window.first, now - first.t > 0.05 {
            inst = Double(done - first.bytes) / (now - first.t)
        }
        let f = min(1, Double(done) / Double(total))
        var eta: TimeInterval?
        let avg = average
        if avg > 0, done > 0 {
            let phaseRemaining = Double(total - min(done, total)) / avg
            let phaseTotal = Double(total) / avg
            eta = phaseRemaining + phaseTotal * remainingFactor
        }
        sink(.progress(JobProgress(phase: phase, fraction: base + span * f, done: done, total: total, speed: inst, eta: eta)))
    }
}

/// Egyetlen háttérlépés: amíg az előző adag feldolgozása itt fut, a hívó már a következőt olvashatja be.
/// Két puffert váltogatva az olvasás és az írás nem várakoztatja egymást.
final class BackgroundStep {
    private let queue = DispatchQueue(label: "hu.szotyi.disktools.pipeline", qos: .userInitiated)
    private let group = DispatchGroup()
    private var failure: Error?

    /// Megvárja az előző lépést, és továbbadja a hibáját.
    func finish() throws {
        group.wait()
        if let failure {
            self.failure = nil
            throw failure
        }
    }

    /// A következő lépés indítása (az előzőt a hívónak előbb a `finish` hívással meg kell várnia).
    func start(_ work: @escaping () throws -> Void) {
        queue.async(group: group) {
            do { try work() } catch { self.failure = error }
        }
    }

    /// Hibaágon: megvárja, amíg a háttérlépés biztosan nem használja már a puffereket és a fájlokat.
    func drain() { group.wait() }
}

/// Lapra igazított I/O puffer (a nyers eszközök ezt igénylik a gyors, másolás nélküli átvitelhez).
final class AlignedBuffer {
    let ptr: UnsafeMutableRawPointer
    let size: Int

    init(size: Int) {
        var p: UnsafeMutableRawPointer?
        let rc = posix_memalign(&p, 16384, max(size, 16384))
        precondition(rc == 0 && p != nil, L("Nincs elég memória a pufferhez"))
        ptr = p!
        self.size = size
        memset(ptr, 0, size)
    }

    deinit { free(ptr) }
}

/// A háttérszál eseményeit összegyűjti, és kötegben, legfeljebb `interval` másodpercenként egyszer adja tovább.
/// Az első esemény azonnal továbbmegy, az utolsó sem vész el.
final class EventBuffer {
    private let interval: Double
    private let keepsOnlyLast: Bool
    private let queue: DispatchQueue
    private let deliver: ([JobEvent]) -> Void
    private let lock = NSLock()
    private var pending: [JobEvent] = []
    private var scheduled = false
    private var lastDelivery = -Double.infinity

    init(interval: Double, keepsOnlyLast: Bool = false, queue: DispatchQueue = .main, deliver: @escaping ([JobEvent]) -> Void) {
        self.interval = interval
        self.keepsOnlyLast = keepsOnlyLast
        self.queue = queue
        self.deliver = deliver
    }

    func add(_ event: JobEvent) {
        lock.lock(); defer { lock.unlock() }
        if keepsOnlyLast { pending.removeAll(keepingCapacity: true) }
        pending.append(event)
        guard !scheduled else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + max(0, lastDelivery + interval - monotonicNow())) { self.flush() }
    }

    private func flush() {
        lock.lock()
        let batch = pending
        pending = []
        scheduled = false
        lastDelivery = monotonicNow()
        lock.unlock()
        deliver(batch)
    }
}
