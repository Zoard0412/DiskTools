import Foundation

struct ShellResult {
    let status: Int32
    let stdout: Data
    let stderr: String
    let timedOut: Bool
    var cancelled = false

    var ok: Bool { status == 0 && !timedOut && !cancelled }
    var text: String { String(data: stdout, encoding: .utf8) ?? "" }
    /// A hibaüzenet rövid, megjeleníthető formája.
    var message: String {
        if timedOut { return L("A művelet nem válaszolt időben (időtúllépés).") }
        if cancelled { return L("Megszakítva.") }
        let e = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !e.isEmpty { return e }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Külső parancs futtatása időkorláttal. A beragadt (kernelben várakozó) folyamatra sem várunk a végtelenségig.
enum Shell {
    @discardableResult
    static func run(_ tool: String, _ args: [String], timeout: TimeInterval = 30, control: JobControl? = nil,
                    input: String? = nil, environment: [String: String] = [:], onOutput: ((String) -> Void)? = nil) -> ShellResult {
        let p = Process()
        if !environment.isEmpty { p.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 } }
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe
        var inPipe: Pipe?
        if input != nil {
            inPipe = Pipe()
            p.standardInput = inPipe
        } else {
            p.standardInput = FileHandle.nullDevice
        }

        let lock = NSLock()
        var out = Data(), err = Data()
        var partial = Data()   // a darab végén kettévágott több bájtos betű eleje
        let readers = DispatchGroup()
        readers.enter()
        outPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                readers.leave()
            } else {
                lock.lock(); out.append(d); lock.unlock()
                if let onOutput {
                    partial.append(d)
                    let text = Shell.takeText(&partial)
                    if !text.isEmpty { onOutput(text) }
                }
            }
        }
        readers.enter()
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty {
                h.readabilityHandler = nil
                readers.leave()
            } else {
                lock.lock(); err.append(d); lock.unlock()
            }
        }

        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do {
            try p.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return ShellResult(status: -1, stdout: Data(), stderr: L("Nem indítható: \(tool) (\(error.localizedDescription))"), timedOut: false)
        }

        if let inPipe, let input {
            // Rövid, előre megadott válasz (pl. megerősítés) a program bemenetére.
            try? inPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? inPipe.fileHandleForWriting.close()
        }

        var timedOut = false
        var cancelled = false
        let deadline = monotonicNow() + timeout
        while done.wait(timeout: .now() + 0.2) == .timedOut {
            if let control, control.isCancelled { cancelled = true }
            if monotonicNow() >= deadline { timedOut = true }
            if cancelled || timedOut {
                p.terminate()
                if done.wait(timeout: .now() + 3) == .timedOut {
                    kill(p.processIdentifier, SIGKILL)
                    _ = done.wait(timeout: .now() + 2)
                }
                break
            }
        }
        _ = readers.wait(timeout: .now() + 2)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        lock.lock()
        let o = out, e = String(data: err, encoding: .utf8) ?? ""
        lock.unlock()
        let status: Int32 = p.isRunning ? -1 : p.terminationStatus
        return ShellResult(status: cancelled ? -2 : status, stdout: o, stderr: e, timedOut: timedOut, cancelled: cancelled)
    }

    /// A puffer dekódolható része; egy félbevágott UTF-8 betű a pufferben marad a következő darabig.
    static func takeText(_ data: inout Data) -> String {
        for tail in 0...min(3, data.count) {
            if let s = String(data: data.dropLast(tail), encoding: .utf8) {
                data = Data(data.suffix(tail))
                return s
            }
        }
        // Nem UTF-8 kimenet: cserekarakterekkel, de semmi nem vész el.
        let s = String(decoding: data, as: UTF8.self)
        data = Data()
        return s
    }

    static func diskutil(_ args: [String], timeout: TimeInterval = 60, control: JobControl? = nil,
                         input: String? = nil, onOutput: ((String) -> Void)? = nil) -> ShellResult {
        run("/usr/sbin/diskutil", args, timeout: timeout, control: control, input: input, onOutput: onOutput)
    }
}
