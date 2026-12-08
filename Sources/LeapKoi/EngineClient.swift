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
    private static let maxLineBytes = 4 * 1024 * 1024
    private static let sensitivePattern = try? NSRegularExpression(
        pattern: #"(?i)(?:glpat-|glrt-|gloas-|gldt-|glcbt-|glptt-|glsoat-|glffct-|glft-|"(?:access_token|refresh_token|gitlab_token|fallback_token|private[-_]token|token|password|secret|authorization)"\s*:\s*"[^"]*"|private-token\s*[:=]\s*|authorization\s*[:=]\s*(?:bearer\s+)?|bearer\s+|(?:token|password|secret)\s*[:=]\s*)[^\s,;\"']*"#
    )

    private let stateLock = NSLock()
    private var _process: Process?
    private var _input: FileHandle?
    private let inputQueue = DispatchQueue(label: "leapkoi.engine.input")
    var onEvent: (([String: Any]) -> Void)?
    var onExit: (() -> Void)?

    private var process: Process? {
        get { stateLock.withLock { _process } }
        set { stateLock.withLock { _process = newValue } }
    }

    private var input: FileHandle? {
        get { stateLock.withLock { _input } }
        set { stateLock.withLock { _input = newValue } }
    }

    var isRunning: Bool { process?.isRunning == true }

    func launch(dataDirectory: URL) throws {
        if isRunning { return }
        // The worker may close stdin while a queued write is in flight. A
        // default SIGPIPE would terminate the whole app.
        signal(SIGPIPE, SIG_IGN)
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
        // Dedicated per-launch queues prevent a stalled reader from a previous
        // worker (e.g. inherited by a grandchild) from ever blocking launch().
        let launchID = UUID().uuidString.prefix(8)
        let stdoutQueue = DispatchQueue(label: "leapkoi.engine.output.\(launchID)")
        let stderrQueue = DispatchQueue(label: "leapkoi.engine.errors.\(launchID)")

        func startReaders() {
            stdoutQueue.async { [weak self] in
                defer { readers.leave() }
                var buffer = Data()
                var overflowed = false
                while true {
                    let data = stdoutHandle.availableData
                    if data.isEmpty { break }
                    self?.consumeStdout(data, into: &buffer, overflowed: &overflowed, from: child)
                }
                if !overflowed && !buffer.isEmpty {
                    self?.dispatchStdoutLine(buffer, from: child)
                }
            }
            stderrQueue.async { [weak self] in
                defer { readers.leave() }
                var errorBuffer = Data()
                var overflowed = false
                while true {
                    let data = stderrHandle.availableData
                    if data.isEmpty { break }
                    self?.consumeStderr(data, into: &errorBuffer, overflowed: &overflowed, from: child)
                }
                if !overflowed && !errorBuffer.isEmpty {
                    self?.emitStderrLog(errorBuffer, from: child)
                }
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
        stateLock.withLock {
            _process = child
            _input = stdin.fileHandleForWriting
        }
        do {
            try child.run()
        } catch {
            stateLock.withLock {
                _input = nil
                _process = nil
            }
            try? stdin.fileHandleForWriting.close()
            throw error
        }
        startReaders()
    }

    private func consumeStdout(_ data: Data, into buffer: inout Data, overflowed: inout Bool, from child: Process) {
        if overflowed {
            if let newline = data.firstIndex(of: 10) {
                overflowed = false
                let remainder = data[(newline + 1)...]
                if !remainder.isEmpty {
                    consumeStdout(Data(remainder), into: &buffer, overflowed: &overflowed, from: child)
                }
            }
            return
        }
        buffer.append(data)
        var cursor = buffer.startIndex
        while let newline = buffer[cursor...].firstIndex(of: 10) {
            let line = Data(buffer[cursor..<newline])
            cursor = newline + 1
            dispatchStdoutLine(line, from: child)
        }
        if cursor > buffer.startIndex {
            buffer = Data(buffer[cursor...])
        }
        if buffer.count > Self.maxLineBytes {
            buffer.removeAll(keepingCapacity: false)
            overflowed = true
            emitStderrLog(Data("执行引擎输出单行超过 4MB 上限，已丢弃异常帧".utf8), from: child)
        }
    }

    private func dispatchStdoutLine(_ line: Data, from child: Process) {
        guard !line.isEmpty else { return }
        guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            let preview = Self.redact(String(decoding: line.prefix(200), as: UTF8.self))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.process === child else { return }
                self.onEvent?(["type": "log", "level": "warning", "message": "忽略无法解析的引擎事件：\(preview)"])
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.process === child else { return }
            self.onEvent?(event)
        }
    }

    private func consumeStderr(_ data: Data, into errorBuffer: inout Data, overflowed: inout Bool, from child: Process) {
        if overflowed {
            if let newline = data.firstIndex(of: 10) {
                overflowed = false
                let remainder = data[(newline + 1)...]
                if !remainder.isEmpty {
                    consumeStderr(Data(remainder), into: &errorBuffer, overflowed: &overflowed, from: child)
                }
            }
            return
        }
        errorBuffer.append(data)
        var cursor = errorBuffer.startIndex
        while let newline = errorBuffer[cursor...].firstIndex(of: 10) {
            let line = Data(errorBuffer[cursor..<newline])
            cursor = newline + 1
            emitStderrLog(line, from: child)
        }
        if cursor > errorBuffer.startIndex {
            errorBuffer = Data(errorBuffer[cursor...])
        }
        if errorBuffer.count > Self.maxLineBytes {
            errorBuffer.removeAll(keepingCapacity: false)
            overflowed = true
        }
    }

    private func emitStderrLog(_ data: Data, from child: Process) {
        let text = Self.redact(String(decoding: data, as: UTF8.self)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.process === child else { return }
            self.onEvent?(["type": "log", "level": "error", "message": text])
        }
    }

    private static func redact(_ text: String) -> String {
        guard let regex = sensitivePattern else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[已隐藏敏感信息]")
    }

    @discardableResult
    func send(_ command: String, settings: AppSettings? = nil, values: [String: Any] = [:]) -> Bool {
        var payload = values
        payload["command"] = command
        if let settings {
            guard let encodedSettings = settings.encodedDictionary() else {
                emitCommandError(command: command, requestId: values["request_id"],
                                 message: "无法编码应用设置：\(command)")
                return false
            }
            payload["settings"] = encodedSettings
        }
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            emitCommandError(command: command, requestId: values["request_id"],
                             message: "无法编码执行引擎命令：\(command)")
            return false
        }
        let (handle, currentProcess) = stateLock.withLock { (_input, _process) }
        guard let handle else {
            emitCommandError(command: command, requestId: values["request_id"],
                             message: "执行引擎未运行")
            return false
        }
        let requestId = values["request_id"]
        data.append(10)
        inputQueue.async { [weak self] in
            do {
                try handle.write(contentsOf: data)
            } catch {
                self?.stateLock.withLock {
                    if self?._input === handle { self?._input = nil }
                }
                DispatchQueue.main.async {
                    guard let self, self.process === currentProcess else { return }
                    self.emitCommandError(command: command, requestId: requestId,
                                          message: "无法连接执行引擎：\(error.localizedDescription)")
                }
            }
        }
        return true
    }

    private func emitCommandError(command: String, requestId: Any?, message: String) {
        var event: [String: Any] = [
            "type": "error",
            "command": command,
            "operation_rejected": true,
            "message": message
        ]
        if let requestId { event["request_id"] = requestId }
        onEvent?(event)
    }

    func shutdown() {
        let handle = stateLock.withLock { () -> FileHandle? in
            let current = _input
            _input = nil
            return current
        }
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
