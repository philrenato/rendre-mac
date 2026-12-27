import Foundation

/// A computer the user added by hand (Preferences › Computers). Its address is the last one that answered; nothing is ever looked up
/// by scanning.
public struct Computer: Codable, Equatable, Sendable {
    public var name: String
    public var address: String
    public var user: String
    /// The worker program on that computer; the command line is fixed around it.
    public var worker: String
    public var enabled = true
    public var lastSeen: Date?
    public var release: String?
    public var gpu: String?
    public init(name: String, address: String, user: String, worker: String) { self.name = name; self.address = address; self.user = user; self.worker = worker }
}

/// The computers list, a JSON file in Application Support (RENDRE_SUPERIMPUTE_DIR moves it, for the gates).
public enum Computers {
    public static var dir: URL {
        // as AppPaths.env: a released app reads no folder override
        let released = Bundle.main.bundleIdentifier != nil && Bundle.main.object(forInfoDictionaryKey: "RendreDevBuild") as? Bool != true
        if !released, let d = ProcessInfo.processInfo.environment["RENDRE_SUPERIMPUTE_DIR"], !d.isEmpty { return URL(fileURLWithPath: d, isDirectory: true) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Rendre/Superimpute", isDirectory: true)
    }
    static var file: URL { dir.appendingPathComponent("computers.json") }
    /// The host keys Rendre pins, apart from the user's own known_hosts.
    public static var knownHosts: URL { dir.appendingPathComponent("known_hosts") }
    /// Where Rendre for Windows installs its worker (per user); the PC's default SSH shell (cmd) expands the variable.
    public static let windowsWorker = #"%LOCALAPPDATA%\Programs\Rendre\rendre-cli.exe"#

    public static func load() -> [Computer] {
        guard let d = try? Data(contentsOf: file) else { return [] }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Computer].self, from: d)) ?? []
    }
    public static func save(_ list: [Computer]) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(list).write(to: file, options: .atomic)
    }
}

/// One worker over SSH: /usr/bin/ssh with the fixed command, frames on its stdin and stdout, its stderr the log. Events come on a
/// background thread; `send` may be called from any thread.
public final class Link: @unchecked Sendable {
    public let computer: Computer
    private let process = Process()
    private let input = Pipe(), output = Pipe(), errors = Pipe()
    private let lock = NSLock()
    /// Writes have their own lock, so a long upload never holds up the stall check or the reader.
    private let writeLock = NSLock()
    /// Signs of life: any bytes read from the worker or written to it (an upload or a big rows frame in flight counts).
    private let aliveLock = NSLock()
    private var lastSeen = Date()
    public private(set) var lastFrame = Date()
    public private(set) var closed = false
    public private(set) var log = ""
    public var bytesIn = 0, bytesOut = 0
    /// Frames from the worker, then nil once (with the reason) when the stream ends.
    public var onFrame: ((Frame) -> Void)?
    public var onEnd: ((String) -> Void)?

    /// ssh's options: batch mode (never a prompt), the pinned host key only (accept-new on a first Test), Rendre's own known_hosts.
    public static func sshArguments(_ c: Computer, firstContact: Bool, identity: String?) -> [String] {
        var a = ["-T", "-o", "LogLevel=ERROR", "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=4",
                 "-o", "StrictHostKeyChecking=\(firstContact ? "accept-new" : "yes")", "-o", "UserKnownHostsFile=\(Computers.knownHosts.path)"]
        if let identity { a += ["-o", "IdentitiesOnly=yes", "-i", identity] }
        a += ["\(c.user)@\(c.address)", "\"\(c.worker)\" superimpute-worker --proto \(Superimpute.proto)"]
        return a
    }

    public init(_ c: Computer, firstContact: Bool = false, identity: String? = nil, executable: String = "/usr/bin/ssh", arguments: [String]? = nil) throws {
        computer = c
        // a worker whose connection drops must not take this process with it: a write to its closed pipe fails, not SIGPIPE
        signal(SIGPIPE, SIG_IGN)
        guard Self.commandLineSafe(c) else {
            throw SuperimputeError("\(c.name)'s address, user or worker path is not one Rendre will put on a command line")
        }
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments ?? Self.sshArguments(c, firstContact: firstContact, identity: identity)
        process.standardInput = input; process.standardOutput = output; process.standardError = errors
        try process.run()
        let out = output.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            var why = "the connection ended"
            do {
                while let f = try Frame.read({ [weak self] n in try Self.exactly(out, n) { self?.touch() } }) {
                    guard let self else { return }
                    self.lock.lock(); self.lastFrame = Date(); self.lock.unlock()
                    self.touch()
                    self.onFrame?(f)
                }
            } catch { why = "\(error)" }
            guard let self else { return }
            self.process.waitUntilExit()
            if self.process.terminationStatus == 255 && why == "the connection ended" {
                Thread.sleep(forTimeInterval: 0.2)   // the log's last line lands
                let said = self.log.split(separator: "\n").last.map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                why = said.contains("Host key verification failed") || said.contains("REMOTE HOST IDENTIFICATION")
                    ? "its host key is not the one Rendre pinned (\(said))" : "unreachable or refused (ssh exit 255)\(said.isEmpty ? "" : ": \(said)")"
            }
            self.finish(why)
            self.onFrame = nil   // no more frames: whoever listens may hold this link, and would keep it for good
        }
        let err = errors.fileHandleForReading
        Thread.detachNewThread { [weak self] in
            while let d = try? err.read(upToCount: 4096), !d.isEmpty {
                guard let self else { return }
                self.lock.lock(); self.log += String(decoding: d, as: UTF8.self); if self.log.count > 20000 { self.log = String(self.log.suffix(10000)) }; self.lock.unlock()
            }
        }
    }

    static func exactly(_ fh: FileHandle, _ n: Int, _ alive: () -> Void = {}) throws -> Data? {
        var d = Data()
        while d.count < n {
            guard let part = try fh.read(upToCount: min(n - d.count, 1 << 24)), !part.isEmpty else { return d.isEmpty ? nil : d }
            d.append(part)
            alive()
        }
        return d
    }

    private func touch() { aliveLock.lock(); lastSeen = Date(); aliveLock.unlock() }

    /// What goes on the command line: the address and user are plain names (letters, digits, . _ -, an IPv6 address's : and %,
    /// a user's domain by @ or \\), and the worker path holds only characters cmd takes literally inside quotes (letters, digits, space, _ . : \\ % - and
    /// parentheses), so nothing in it can end the quoted string or start another command on the PC.
    public static func commandLineSafe(_ c: Computer) -> Bool {
        // what names and addresses are made of, and no shell's own characters: a ProxyCommand in ~/.ssh/config hands both to a shell
        let word = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-"
        func plain(_ s: String, _ more: String) -> Bool {
            let ok = CharacterSet(charactersIn: word + more)
            return !s.isEmpty && !s.hasPrefix("-") && s.unicodeScalars.allSatisfy { ok.contains($0) }
        }
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 _.:\\%-()")
        return plain(c.address, ":%") && plain(c.user, "@\\") && !c.worker.isEmpty && c.worker.count <= 260
            && c.worker.unicodeScalars.allSatisfy { ok.contains($0) } && !c.worker.hasPrefix("-") && !c.worker.hasSuffix("\\")
    }

    private func finish(_ why: String) {
        lock.lock(); let end = closed ? nil : onEnd; closed = true; onEnd = nil; lock.unlock()
        end?(why)
    }

    /// Seconds since the last bytes moved either way (not since the last whole frame: a long upload or rows frame is alive).
    public var secondsSinceFrame: Double { aliveLock.lock(); defer { aliveLock.unlock() }; return Date().timeIntervalSince(lastSeen) }

    public func send(_ m: [String: Any]) {
        guard let d = try? Frame.encode(json: m) else { return }
        write([d])
    }
    public func send(_ m: [String: Any], payload: Data) {
        guard let h = try? Frame.encode(binary: m, payloadBytes: payload.count) else { return }
        write([h, payload])
    }
    private func write(_ parts: [Data]) {
        writeLock.lock(); defer { writeLock.unlock() }
        lock.lock(); let isClosed = closed; lock.unlock()
        guard !isClosed else { return }
        do {
            for p in parts {
                // in pieces, each a sign of life: a scene upload can take minutes on a slow network
                var at = p.startIndex
                while at < p.endIndex {
                    let end = min(p.endIndex, at + (1 << 20))
                    try input.fileHandleForWriting.write(contentsOf: p[at ..< end])
                    at = end
                    touch()
                }
                lock.lock(); bytesOut += p.count; lock.unlock()
            }
        } catch { }
    }

    /// Stops the worker: cancel, then closes its stdin (EOF is cancel too), then ends ssh.
    public func close(_ why: String) {
        send(["t": "cancel"])
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
        finish(why)
    }
}
