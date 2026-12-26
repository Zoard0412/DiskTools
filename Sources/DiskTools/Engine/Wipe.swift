import Foundation

struct WipeResult {
    var random: Bool
    var totalBytes: UInt64
    var writtenBytes: UInt64 = 0
    var errorBytes: UInt64 = 0
    var speed: Double = 0
    var duration: Double = 0

    var isComplete: Bool { errorBytes == 0 && writtenBytes == totalBytes }
}

/// Biztonságos törlés: a teljes eszköz felülírása nullákkal vagy véletlen adattal.
enum Wiper {
    static func run(device: BlockDevice, random: Bool, control: JobControl, sink: @escaping JobSink) throws -> WipeResult {
        let chunk = 4 * Int(MiB)
        let buffer = AlignedBuffer(size: chunk)
        var rng = SplitMix(seed: UInt64.random(in: 0...UInt64.max))
        let words = buffer.ptr.bindMemory(to: UInt64.self, capacity: chunk / 8)
        var result = WipeResult(random: random, totalBytes: device.size)
        let started = monotonicNow()
        let meter = Meter(total: device.size, phase: random ? L("Felülírás véletlen adattal") : L("Felülírás nullákkal"),
                          base: 0, span: 1, sink: sink)
        sink(.log(L("\(Fmt.bytes(device.size)) felülírása – \(random ? L("véletlen adattal") : L("nullákkal")).")))
        var offset: UInt64 = 0
        var consecutiveErrors = 0
        while offset < device.size {
            try control.check()
            let n = Int(min(UInt64(chunk), device.size - offset))
            if random {
                for i in 0..<((n + 7) / 8) { words[i] = rng.next() }
            }
            do {
                try device.write(at: offset, from: buffer.ptr, count: n)
                result.writtenBytes += UInt64(n)
                consecutiveErrors = 0
            } catch let error as DiskIOError {
                if error.deviceGone { throw JobError(L("A lemez eltűnt a törlés közben (kihúzták?).")) }
                // Kisebb részletekben újra: csak a tényleg írhatatlan rész maradjon felülíratlan.
                let failed = try SurfaceTest.failedParts(n, refine: consecutiveErrors < 2, blockSize: device.blockSize, control: control) { p, m in
                    try device.write(at: offset + UInt64(p), from: buffer.ptr + p, count: m)
                }
                let failedBytes = failed.reduce(0) { $0 + $1.count }
                result.writtenBytes += UInt64(n - failedBytes)
                result.errorBytes += UInt64(failedBytes)
                consecutiveErrors = failedBytes < n ? 0 : consecutiveErrors + 1
                if result.writtenBytes == 0, result.errorBytes >= 32 * MiB {
                    throw JobError(L("Az eszköz nem írható: \(error)"))
                }
            }
            offset += UInt64(n)
            meter.add(n)
        }
        device.flush()
        meter.finish()
        result.duration = monotonicNow() - started
        result.speed = result.duration > 0 ? Double(result.writtenBytes) / result.duration : 0
        return result
    }
}
