import Darwin
import Foundation

// MARK: - OutputRingBuffer

/// Bounded output capture: first bytes and last bytes, with a hard ceiling
/// on what the producer may write before it is killed. Compiler errors put
/// the useful part at the tail while file headers sit at the head.
public final class OutputRingBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var head = Data()
    private var tail = Data()
    private var total = 0
    private var lastActivity: Date
    private let now: @Sendable () -> Date

    public let headCap: Int
    public let tailCap: Int
    /// Accumulated-output ceiling; producers that pass it get killed so a
    /// `yes` flood cannot wedge the app.
    public let killCeiling: Int

    /// Drains the pipes into this buffer and returns. Set by `spawn`; fired
    /// from the termination handler so a snapshot taken at exit cannot miss
    /// bytes the reader had not delivered yet.
    var drain: (@Sendable () -> Void)?

    public convenience init(headCap: Int = 2_048, tailCap: Int = 30_720, killCeiling: Int = 5_242_880) {
        self.init(headCap: headCap, tailCap: tailCap, killCeiling: killCeiling, now: { Date() })
    }

    init(headCap: Int, tailCap: Int, killCeiling: Int, now: @escaping @Sendable () -> Date) {
        self.headCap = headCap
        self.tailCap = tailCap
        self.killCeiling = killCeiling
        self.now = now
        self.lastActivity = now()
    }

    public func append(_ data: Data) {
        lock.lock()
        total += data.count
        lastActivity = now()
        if head.count < headCap {
            head.append(data.subdata(in: 0..<min(data.count, headCap - head.count)))
        }
        tail.append(data)
        if tail.count > tailCap {
            tail.removeFirst(tail.count - tailCap)
        }
        lock.unlock()
    }

    public var exceededKillCeiling: Bool {
        lock.lock()
        defer { lock.unlock() }
        return total > killCeiling
    }

    /// Seconds since the last output byte arrived.
    public var idleInterval: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return now().timeIntervalSince(lastActivity)
    }

    /// Captured text: head, an elision marker when bytes were dropped, tail.
    public var snapshot: String {
        lock.lock()
        defer { lock.unlock() }
        if total <= headCap {
            return String(decoding: head, as: UTF8.self)
        }
        if total <= headCap + tailCap {
            // Full output retained: head covers the first headCap bytes,
            // the tail's last (total - headCap) bytes cover the rest,
            // so the two never overlap.
            let headText = String(decoding: head, as: UTF8.self)
            let tailText = String(decoding: tail.suffix(total - headCap), as: UTF8.self)
            return headText + tailText
        }
        let dropped = total - head.count - tail.count
        let headText = String(decoding: head, as: UTF8.self)
        let tailText = String(decoding: tail, as: UTF8.self)
        return headText
            + "\n[… \(dropped) bytes dropped …]\n"
            + tailText
    }

    /// Last n lines of the tail, for read_background_output.
    public func lastLines(_ n: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        var text = String(decoding: tail, as: UTF8.self)
        let endsWithNewline = text.hasSuffix("\n")
        if endsWithNewline {
            text.removeLast()
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > n else {
            return text + (endsWithNewline ? "\n" : "")
        }
        let suffix = lines.suffix(n).joined(separator: "\n")
        return suffix + (endsWithNewline ? "\n" : "")
    }
}

// MARK: - ShellExecutor

/// Spawn helpers. Reaping lives in BackgroundCommandRegistry: every
/// command, foreground or background, is an entry there first, so the
/// terminationHandler pattern is the only reaping path in the app.
public enum ShellExecutor: Sendable {
    /// Foreground inactivity window; resets on every output event. On
    /// expiry the command is promoted to background instead of killed.
    public static let foregroundInactivity: TimeInterval = 120
    /// Hard wall-clock cap for foreground commands before promotion.
    public static let foregroundWallClock: TimeInterval = 300

    public enum ExecutionError: Error, Sendable {
        case spawnFailed(String)
        case emptyArgv
    }

    // Every spawned process registers here so app quit can kill children
    // synchronously; the registry's async sweep may never run that late.
    private static let quitLock = NSLock()
    private static var liveProcesses: [Process] = []

    static func registerForQuitKill(_ process: Process) {
        quitLock.lock()
        // Prune finished entries on the way in so the table only tracks
        // processes that can still be killed.
        liveProcesses.removeAll { !$0.isRunning }
        liveProcesses.append(process)
        quitLock.unlock()
    }

    /// Synchronous last-resort kill for applicationWillTerminate: async
    /// tasks may never run before the process exits.
    public static func killAllAtQuit() {
        quitLock.lock()
        let processes = liveProcesses
        liveProcesses.removeAll()
        quitLock.unlock()
        for process in processes where process.isRunning {
            process.terminate()
            kill(process.processIdentifier, SIGKILL)
        }
    }

    /// Builds the argv for a permission decision. Tier 0 argv runs as-is
    /// with no shell; everything else runs through zsh -c.
    public static func argv(
        for permission: CommandPermission,
        command: String
    ) -> [String] {
        switch permission {
        case .autoApproved(let argv):
            return argv
        case .sessionApproved, .needsConfirmation:
            return ["/bin/zsh", "-c", command]
        }
    }

    /// Spawns a process with both pipes feeding one ring buffer. The
    /// caller owns reaping via the returned process's terminationHandler.
    static func spawn(
        argv: [String],
        cwd: String
    ) throws -> (process: Process, buffer: OutputRingBuffer) {
        guard let executable = argv.first else {
            throw ExecutionError.emptyArgv
        }

        let process = Process()
        // Parser argv keeps bare binary names; Process needs an absolute
        // path, so resolve through PATH at spawn time.
        process.executableURL = URL(
            fileURLWithPath: executable.contains("/")
                ? executable
                : (CommandPermissionParser.resolveBinary(executable) ?? executable)
        )
        process.arguments = Array(argv.dropFirst())
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)

        var env = ProcessInfo.processInfo.environment
        // API keys never flow into child processes.
        env.removeValue(forKey: "OPENAI_API_KEY")
        process.environment = env
        ShellExecutor.registerForQuitKill(process)

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let buffer = OutputRingBuffer()
        // Blocking reads on a private queue, not readabilityHandler: the
        // handler runs on a runloop, so a child that exits before the loop
        // turns leaves its bytes unread and the exit snapshot empty
        // (measured as a lost echo line on CI). EOF ends each read.
        let readers = DispatchGroup()
        for pipe in [stdoutPipe, stderrPipe] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                defer { readers.leave() }
                while true {
                    let data = pipe.fileHandleForReading.availableData
                    if data.isEmpty { return }
                    buffer.append(data)
                }
            }
        }
        // A process that has exited normally has closed its pipes, so the
        // drain returns without waiting on a still-running child.
        buffer.drain = { _ = readers.wait(timeout: .now() + 2) }

        do {
            try process.run()
        } catch {
            throw ExecutionError.spawnFailed(error.localizedDescription)
        }

        return (process, buffer)
    }
}
