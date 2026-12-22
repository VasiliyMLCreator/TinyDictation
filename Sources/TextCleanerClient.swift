import Foundation
import os

private let cleanerLog = Logger(subsystem: "local.vasiliy.dictation", category: "cleaner")

final class TextCleanerClient {
    private let lock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var isReady = false
    private var nextRequestId: Int = 1
    private var pending: [Int: (String) -> Void] = [:]
    private var cleanerDir: String?

    init() {
        cleanerDir = resolveCleanerDir()
        startIfAvailable()
    }

    deinit {
        stop()
    }

    private func resolveCleanerDir() -> String? {
        if let dir = Bundle.main.object(forInfoDictionaryKey: "TinyDictationCleanerDir") as? String,
           FileManager.default.fileExists(atPath: dir + "/cleaner_daemon.py") {
            return dir
        }
        if let res = Bundle.main.resourceURL?.appendingPathComponent("cleaner").path,
           FileManager.default.fileExists(atPath: res + "/cleaner_daemon.py") {
            return res
        }
        return nil
    }

    func startIfAvailable() {
        lock.lock()
        if process != nil {
            lock.unlock()
            return
        }
        guard let dir = cleanerDir else {
            lock.unlock()
            cleanerLog.info("Cleaner directory not found; smart cleanup will pass through raw text")
            return
        }

        let pythonPath = dir + "/.venv/bin/python"
        let daemonPath = dir + "/cleaner_daemon.py"
        let modelDir = dir + "/exported"
        guard FileManager.default.isExecutableFile(atPath: pythonPath),
              FileManager.default.fileExists(atPath: daemonPath),
              FileManager.default.fileExists(atPath: modelDir + "/cleaner_fp16.onnx") else {
            lock.unlock()
            cleanerLog.warning("Cleaner assets incomplete at \(dir, privacy: .public)")
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = [daemonPath, "--model-dir", modelDir]
        proc.currentDirectoryURL = URL(fileURLWithPath: dir)

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        proc.terminationHandler = { [weak self] _ in
            self?.handleTermination()
        }

        do {
            try proc.run()
            self.process = proc
            self.stdinPipe = inPipe
            self.stdoutPipe = outPipe
            self.isReady = false
            lock.unlock()
            cleanerLog.info("Started mDeBERTa cleaner daemon (pid=\(proc.processIdentifier, privacy: .public))")
            startReaderLoop(handle: outPipe.fileHandleForReading)
        } catch {
            lock.unlock()
            cleanerLog.error("Failed to start cleaner daemon: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func handleTermination() {
        lock.lock()
        let callbacks = pending
        pending.removeAll()
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        isReady = false
        lock.unlock()

        for (_, cb) in callbacks {
            DispatchQueue.main.async { cb("") }
        }
    }

    private func startReaderLoop(handle: FileHandle) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nlRange = buffer.range(of: Data([0x0A])) {
                    let lineData = buffer.subdata(in: buffer.startIndex..<nlRange.lowerBound)
                    buffer.removeSubrange(buffer.startIndex..<nlRange.upperBound)
                    self?.handleLine(lineData)
                }
            }
        }
    }

    private func handleLine(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if obj["ready"] as? Bool == true {
            lock.lock()
            isReady = true
            lock.unlock()
            cleanerLog.info("mDeBERTa FP16 ONNX cleaner daemon is ready")
            return
        }
        guard let id = obj["id"] as? Int else { return }
        let text = obj["text"] as? String ?? ""

        lock.lock()
        let cb = pending.removeValue(forKey: id)
        lock.unlock()

        if let cb {
            DispatchQueue.main.async { cb(text) }
        }
    }

    /// Cleans TinyASR word dictionaries (preserving `start`/`end` timestamps for `[P]` pause markers)
    /// using the persistent FP16 ONNX mDeBERTa daemon, falling back safely to `fallbackText`.
    func clean(
        words: [[String: Any]],
        fallbackText: String,
        timeout: TimeInterval = 1.5,
        completion: @escaping (String) -> Void
    ) {
        guard !words.isEmpty else {
            completion(fallbackText)
            return
        }

        lock.lock()
        let ready = isReady
        let pipe = stdinPipe
        guard ready, let pipe else {
            lock.unlock()
            startIfAvailable()
            completion(fallbackText)
            return
        }

        let reqId = nextRequestId
        nextRequestId += 1

        var finished = false
        let finishOnce: (String) -> Void = { result in
            if finished { return }
            finished = true
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            completion(trimmed.isEmpty ? fallbackText : trimmed)
        }

        pending[reqId] = finishOnce
        lock.unlock()

        let payload: [String: Any] = [
            "id": reqId,
            "words": words,
            "pause_sec": 0.55
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload) else {
            lock.lock()
            pending.removeValue(forKey: reqId)
            lock.unlock()
            DispatchQueue.main.async { finishOnce(fallbackText) }
            return
        }

        var line = jsonData
        line.append(0x0A)
        do {
            try pipe.fileHandleForWriting.write(contentsOf: line)
        } catch {
            lock.lock()
            pending.removeValue(forKey: reqId)
            lock.unlock()
            DispatchQueue.main.async { finishOnce(fallbackText) }
            return
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let expired = self.pending.removeValue(forKey: reqId)
            self.lock.unlock()
            if let expired {
                cleanerLog.warning("Cleaner request \(reqId, privacy: .public) timed out; using raw ASR text")
                expired(fallbackText)
            }
        }
    }

    func stop() {
        lock.lock()
        let proc = process
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        isReady = false
        pending.removeAll()
        lock.unlock()

        if let proc, proc.isRunning {
            proc.terminate()
        }
    }
}
