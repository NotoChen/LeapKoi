import Darwin
import Foundation

protocol EngineConnection: AnyObject {
    var onEvent: (([String: Any]) -> Void)? { get set }
    var onExit: (() -> Void)? { get set }
    var isRunning: Bool { get }
    func launch(dataDirectory: URL) throws
    @discardableResult func send(_ command: String, settings: AppSettings?, values: [String: Any]) -> Bool
    func shutdown()
    func terminate()
}

extension EngineConnection {
    @discardableResult
    func send(_ command: String, settings: AppSettings? = nil) -> Bool {
        send(command, settings: settings, values: [:])
    }
    @discardableResult
    func send(_ command: String, values: [String: Any]) -> Bool {
        send(command, settings: nil, values: values)
    }
}

final class EngineClient: EngineConnection {
    private var process: Process?
    private var input: FileHandle?
    private let inputQueue = DispatchQueue(label: "leapkoi.engine.input")
    private let outputQueue = DispatchQueue(label: "leapkoi.engine.output")
    private let errorQueue = DispatchQueue(label: "leapkoi.engine.errors")
    private var buffer = Data()
    private var errorBuffer = Data()
    var onEvent: (([String: Any]) -> Void)?
    var onExit: (() -> Void)?
    var isRunning: Bool { process?.isRunning == true }

    func launch(dataDirectory: URL) throws {
        if isRunning { return }
        // The worker may close stdin while a queued write is in flight. A
        // default SIGPIPE would terminate the whole app.
        signal(SIGPIPE, SIG_IGN)
        outputQueue.sync { buffer.removeAll(keepingCapacity: true) }
        errorQueue.sync { errorBuffer.removeAll(keepingCapacity: true) }
        let resources = Bundle.main.resourceURL
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = resources.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("Engine/worker.py").path) ? $0 : nil } ?? source
        let embedded = root.appendingPathComponent("Runtime/bin/python3")
        let candidates = [embedded, FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/python3"), URL(fileURLWithPath: "/opt/homebrew/bin/python3"), URL(fileURLWithPath: "/usr/bin/python3")]
        guard let python = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw NSError(domain: "LeapKoi", code: 1, userInfo: [NSLocalizedDescriptionKey: "应用内的 Python 运行组件缺失，请重新安装应用"])
        }
        let worker = root.appendingPathComponent("Engine/worker.py")
        guard FileManager.default.fileExists(atPath: worker.path) else {
            throw NSError(domain: "LeapKoi", code: 2, userInfo: [NSLocalizedDescriptionKey: "应用内的执行引擎缺失"])
        }
        let child = Process()
        child.executableURL = python
        child.arguments = ["-B", "-u", worker.path]
        child.currentDirectoryURL = root
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONNOUSERSITE"] = "1"
        env.removeValue(forKey: "PYTHONHOME")
        env.removeValue(forKey: "PYTHONPATH")
        env["LEAPKOI_DATA_DIR"] = dataDirectory.path
        env["PATH"] = [root.appendingPathComponent("bin").path, NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
        child.environment = env
        let stdout = Pipe(), stdin = Pipe(), stderr = Pipe()
        child.standardOutput = stdout
        child.standardInput = stdin
        child.standardError = stderr
        let stdoutHandle = stdout.fileHandleForReading
        let stderrHandle = stderr.fileHandleForReading
        let readers = DispatchGroup()
        readers.enter()
        readers.enter()
        func startReaders() {
            outputQueue.async { [weak self] in
                defer { readers.leave() }
                while true {
                    // availableData returns as soon as the pipe has bytes.
                    // readData(ofLength:) waits for the full length or EOF,
                    // which delayed every engine event until exit.
                    let data = stdoutHandle.availableData
                    if data.isEmpty { break }
                    self?.consume(data)
                }
            }
            errorQueue.async { [weak self] in
                defer { readers.leave() }
                while true {
                    let data = stderrHandle.availableData
                    if data.isEmpty { break }
                    self?.consumeError(data)
                }
                self?.flushErrorBuffer()
            }
        }
        child.terminationHandler = { [weak self] finished in
            // Drain whatever the worker printed before its exit event. A
            // grandchild that inherited the pipe must not block quitting
            // forever, so the wait is bounded.
            DispatchQueue.global().async {
                _ = readers.wait(timeout: .now() + 2)
                DispatchQueue.main.async {
                    guard let self, self.process === finished else { return }
                    self.input = nil
                    self.onEvent?(["type": "worker_exit", "code": finished.terminationStatus])
                    self.onExit?()
                }
            }
        }
        process = child
        input = stdin.fileHandleForWriting
        do {
            try child.run()
        } catch {
            input = nil
            process = nil
            try? stdin.fileHandleForWriting.close()
            throw error
        }
        startReaders()
    }

    private func consume(_ data: Data) {
        buffer.append(data)
        while let index = buffer.firstIndex(of: 10) {
            let line = Data(buffer[..<index])
            buffer.removeSubrange(...index)
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            DispatchQueue.main.async { [weak self] in self?.onEvent?(event) }
        }
    }

    private func consumeError(_ data: Data) {
        errorBuffer.append(data)
        while let index = errorBuffer.firstIndex(of: 10) {
            let line = Data(errorBuffer[..<index])
            errorBuffer.removeSubrange(...index)
            emitLog(line)
        }
    }

    private func flushErrorBuffer() {
        guard !errorBuffer.isEmpty else { return }
        let rest = errorBuffer
        errorBuffer.removeAll(keepingCapacity: true)
        emitLog(rest)
    }

    private func emitLog(_ data: Data) {
        let text = String(decoding: data, as: UTF8.self)
        guard !text.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onEvent?(["type": "log", "level": "error", "message": text])
        }
    }

    @discardableResult
    func send(_ command: String, settings: AppSettings? = nil, values: [String: Any] = [:]) -> Bool {
        var payload = values
        payload["command"] = command
        if let settings { payload["settings"] = settings.dictionary() }
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            onEvent?(["type": "error", "command": command, "operation_rejected": true,
                      "message": "无法编码执行引擎命令：\(command)"])
            return false
        }
        guard let handle = input else {
            onEvent?(["type": "error", "command": command, "operation_rejected": true,
                      "message": "执行引擎未运行"])
            return false
        }
        data.append(10)
        inputQueue.async { [weak self] in
            do {
                try handle.write(contentsOf: data)
            } catch {
                DispatchQueue.main.async {
                    self?.onEvent?(["type": "error", "command": command, "operation_rejected": true,
                                    "message": "无法连接执行引擎：\(error.localizedDescription)"])
                }
            }
        }
        return true
    }

    func shutdown() {
        let handle = input
        input = nil
        inputQueue.async {
            guard let handle else { return }
            var data = Data(#"{"command":"shutdown"}"#.utf8)
            data.append(10)
            try? handle.write(contentsOf: data)
            try? handle.close()
        }
    }

    func terminate() {
        guard let child = process, child.isRunning else { return }
        child.terminate()
        // Python may be stuck inside a synchronous external command. Give it
        // a moment to unwind, then make sure app quit cannot hang on it.
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
            if child.isRunning {
                kill(child.processIdentifier, SIGKILL)
            }
        }
    }
}
