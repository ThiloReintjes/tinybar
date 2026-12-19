import Foundation

/// A short-lived CLI that answers newline-delimited JSON-RPC on stdio. It and its process group are
/// gone before `run` returns, and the deadline holds even if it ignores SIGTERM.
struct StdioRPC {
    /// What errors call it. The CLI's own words can carry credentials, so they're never passed on.
    let name: String
    private let input: FileHandle
    private var reader: LineReader

    private init(name: String, input: FileHandle, reader: LineReader) {
        self.name = name
        self.input = input
        self.reader = reader
    }

    /// `grace` is how long the CLI gets to exit by itself once its input closes, for one that saves
    /// state as it goes, even after a failed call, since it may still be saving. Past it, or past
    /// `timeout`, the group is killed.
    static func run<T>(
        name: String, executable: String, arguments: [String], environment: [String: String],
        directory: URL? = nil, timeout: TimeInterval, grace: TimeInterval = 0,
        _ body: (inout StdioRPC) throws -> T
    ) throws -> T {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw ProviderError.unexpected("Could not prepare \(name) input")
        }
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        let program = URL(fileURLWithPath: executable).lastPathComponent
        do { try process.run() } catch { throw ProviderError.unexpected("Could not launch \(program): \(error.localizedDescription)") }
        let deadline = DispatchTime.now() + timeout
        // Process creates its own group on macOS; include an npm launcher's native child.
        let pid = process.processIdentifier
        let target = getpgid(pid) == pid ? -pid : pid
        defer {
            try? stdin.fileHandleForWriting.close()
            if grace > 0 {
                // Keep reading, so output it writes while shutting down can't fill the pipe and block it.
                let output = stdout.fileHandleForReading
                DispatchQueue.global(qos: .utility).async { while !output.availableData.isEmpty {} }
                let waitUntil = min(DispatchTime.now() + grace, deadline)
                if waitUntil > .now() { _ = exited.wait(timeout: waitUntil) }
            }
            kill(target, SIGKILL)
            process.waitUntilExit()
        }

        // SIGTERM can be ignored; kill the group so inherited stdout handles close too.
        let watchdog = DispatchWorkItem { kill(target, SIGKILL) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline, execute: watchdog)
        defer { watchdog.cancel() }

        var rpc = StdioRPC(name: name, input: stdin.fileHandleForWriting, reader: LineReader(handle: stdout.fileHandleForReading, name: name))
        return try body(&rpc)
    }

    func send(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        do { try input.write(contentsOf: data) }
        catch { throw ProviderError.unexpected("\(name) closed its input") }
    }

    /// The answer to request `id`, skipping notifications and anything else on the way.
    mutating func response(id: Int) throws -> [String: Any] {
        while let line = try reader.next() {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  (obj["id"] as? NSNumber)?.intValue == id
            else { continue }
            if obj["error"] is [String: Any] {
                throw ProviderError.unexpected("\(name) request failed")
            }
            return obj
        }
        throw ProviderError.unexpected("\(name) exited without answering")
    }

    /// The `result` object of request `id`, as JSON.
    mutating func result(id: Int) throws -> Data {
        guard let result = try response(id: id)["result"] as? [String: Any] else {
            throw ProviderError.unexpected("\(name): no result")
        }
        return try JSONSerialization.data(withJSONObject: result)
    }
}

/// Minimal blocking newline reader over a pipe.
struct LineReader {
    let handle: FileHandle
    let name: String
    private var buffer = Data()

    init(handle: FileHandle, name: String) {
        self.handle = handle
        self.name = name
    }

    mutating func next() throws -> Data? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return Data(line)
            }
            let chunk = handle.availableData
            if chunk.isEmpty {
                guard !buffer.isEmpty else { return nil }
                defer { buffer.removeAll() }
                return buffer
            }
            buffer.append(chunk)
            guard buffer.count <= 1 << 20 else { throw ProviderError.unexpected("\(name) response is too large") }
        }
    }
}
