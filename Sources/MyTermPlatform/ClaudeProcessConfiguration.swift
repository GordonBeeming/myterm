import Darwin
import Foundation
import MyTermCore

/// Which Claude sign-in a running Claude Code process uses, read from the process itself.
///
/// The hook names the account on every report, but a report replayed by a session host built
/// before hooks carried the account names none. The process's own environment still says which
/// `CLAUDE_CONFIG_DIR` it was started with, and that never changes for the life of the process.
enum ClaudeProcessConfiguration {
    /// How far below the shell to look. The hook walks the same number of ancestors.
    static let maximumDepth = 16
    /// A bound on the processes inspected, so a pane running a large build stays cheap to ask.
    static let maximumProcesses = 512

    static func isClaudeProcess(_ processID: pid_t) -> Bool {
        arguments(of: processID)?.isClaude == true
    }

    /// The same answer as `isClaudeProcess(_:)`, remembered per process so a pane that keeps running
    /// Claude doesn't re-read its arguments (two `sysctl` calls and an environment parse) on every poll.
    /// The key carries the start time and the kernel's name for the process, so a reused pid and an
    /// `exec` into another program both miss. When the process can't be identified, ask every time.
    static func isClaudeProcess(
        _ processID: pid_t,
        named name: String,
        cache: ClaudeProcessVerdictCache = .shared
    ) -> Bool {
        guard let info = bsdInfo(of: processID) else { return isClaudeProcess(processID) }
        let identity = ClaudeProcessIdentity(
            pid: processID, startSeconds: info.pbi_start_tvsec,
            startMicroseconds: info.pbi_start_tvusec, name: name)
        return isClaudeProcess(identity: identity, cache: cache) { arguments(of: $0.pid)?.isClaude }
    }

    static func isClaudeProcess(
        identity: ClaudeProcessIdentity,
        cache: ClaudeProcessVerdictCache,
        probe: (ClaudeProcessIdentity) -> Bool?
    ) -> Bool {
        if let cached = cache.verdict(for: identity) { return cached }
        // Nil is a read that failed, not an answer. A process whose arguments were briefly
        // unreadable would otherwise stay "not Claude" for its whole life.
        guard let verdict = probe(identity) else { return false }
        cache.record(verdict, for: identity)
        return verdict
    }

    /// The configuration of the outermost `claude` below `shellProcessID` that is in the terminal's
    /// foreground process group. A Claude started from inside another one belongs to that
    /// conversation, not to the pane, which the hook also ignores; a background Claude may run under
    /// another sign-in, so it never answers for the pane. Nil when no such `claude` runs there or its
    /// arguments cannot be read.
    static func configuration(belowShell shellProcessID: pid_t) -> ClaudeConfiguration? {
        guard shellProcessID > 1, let foregroundGroup = terminalForegroundGroup(of: shellProcessID),
              let claude = outermostClaude(below: shellProcessID, inGroup: foregroundGroup) else { return nil }
        return ClaudeConfiguration(environmentValue: claude.arguments.environment["CLAUDE_CONFIG_DIR"])
    }

    /// Recover a missed hook from the running foreground Claude process's PID-indexed record.
    static func conversation(belowShell shellProcessID: pid_t) -> AgentSessionHandle? {
        guard shellProcessID > 1, let group = terminalForegroundGroup(of: shellProcessID),
              let claude = outermostClaude(below: shellProcessID, inGroup: group),
              let process = bsdInfo(of: claude.pid),
              let configuration = ClaudeConfiguration(environmentValue: claude.arguments.environment["CLAUDE_CONFIG_DIR"])
        else { return nil }
        let root: URL
        switch configuration {
        case .standard: root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        case .directory(let directory): root = directory
        }
        let record = root.appendingPathComponent("sessions/\(claude.pid).json")
        let started = Date(timeIntervalSince1970: Double(process.pbi_start_tvsec) + Double(process.pbi_start_tvusec) / 1_000_000)
        guard let properties = try? record.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
              properties.isRegularFile == true, properties.isSymbolicLink != true,
              let modified = properties.contentModificationDate, modified >= started else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: record) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 64 * 1_024 + 1),
              let current = bsdInfo(of: claude.pid), current.pbi_start_tvsec == process.pbi_start_tvsec,
              current.pbi_start_tvusec == process.pbi_start_tvusec else { return nil }
        return conversation(from: data, pid: claude.pid, configuration: configuration)
    }

    static func conversation(from data: Data, pid: pid_t, configuration: ClaudeConfiguration) -> AgentSessionHandle? {
        struct Record: Decodable {
            let pid: pid_t
            let sessionId: String
            let cwd: String
        }
        guard data.count <= 64 * 1_024, let record = try? JSONDecoder().decode(Record.self, from: data),
              record.pid == pid, UUID(uuidString: record.sessionId) != nil, record.cwd.hasPrefix("/") else { return nil }
        return AgentSessionHandle(agent: "claude", sessionID: record.sessionId,
                                  workingDirectory: URL(fileURLWithPath: record.cwd, isDirectory: true),
                                  claudeConfiguration: configuration)
    }

    private static func outermostClaude(below root: pid_t, inGroup group: pid_t) -> (pid: pid_t, arguments: ProcessArguments)? {
        var level = [root]
        var inspected = 0
        for _ in 0..<maximumDepth {
            var next: [pid_t] = []
            for parent in level {
                for child in children(of: parent) {
                    inspected += 1
                    guard inspected <= maximumProcesses else { return nil }
                    if processGroup(of: child) == group, let arguments = arguments(of: child),
                       arguments.isClaude {
                        return (child, arguments)
                    }
                    next.append(child)
                }
            }
            guard !next.isEmpty else { return nil }
            level = next
        }
        return nil
    }

    /// The process group in front of the shell's terminal. Nil when the shell has no terminal.
    private static func terminalForegroundGroup(of processID: pid_t) -> pid_t? {
        guard let info = bsdInfo(of: processID), info.e_tpgid > 0 else { return nil }
        return pid_t(info.e_tpgid)
    }

    private static func processGroup(of processID: pid_t) -> pid_t? {
        bsdInfo(of: processID).map { pid_t($0.pbi_pgid) }
    }

    private static func bsdInfo(of processID: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(processID, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    private static func children(of parent: pid_t) -> [pid_t] {
        var capacity = 32
        while capacity <= 4_096 {
            var pids = [pid_t](repeating: 0, count: capacity)
            let count = pids.withUnsafeMutableBytes { buffer in
                proc_listchildpids(parent, buffer.baseAddress, Int32(buffer.count))
            }
            guard count >= 0 else { return [] }
            // A full buffer may have cut the list short, so ask again with room to spare.
            if count < capacity { return Array(pids.prefix(Int(count)).filter { $0 > 0 }) }
            capacity *= 2
        }
        return []
    }

    private static func arguments(of processID: pid_t) -> ProcessArguments? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, processID]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &bytes, &size, nil, 0) == 0 else { return nil }
        return arguments(fromProcArgs: Data(bytes.prefix(size)))
    }

    /// What `KERN_PROCARGS2` says about a process.
    struct ProcessArguments: Equatable {
        /// The path the process was started from, as given to exec. For Claude Code that is the
        /// `claude` link, while the kernel's process name is the versioned file it points at.
        let executablePath: String
        let environment: [String: String]

        /// Matches the name the hook looks for, the last part of the path the process was started as.
        var isClaude: Bool { (executablePath as NSString).lastPathComponent == "claude" }
    }

    /// Parses a `KERN_PROCARGS2` buffer: a native `Int32` argument count, the executable path, NUL
    /// padding, that many NUL-terminated arguments, then NUL-terminated `NAME=value` entries up to an
    /// empty one or the end. Nil when the buffer is too short to hold what it claims.
    static func arguments(fromProcArgs data: Data) -> ProcessArguments? {
        let bytes = [UInt8](data)
        let countSize = MemoryLayout<Int32>.size
        guard bytes.count >= countSize else { return nil }
        let argumentCount = bytes.prefix(countSize).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        guard argumentCount >= 0 else { return nil }

        var index = countSize
        guard let pathEnd = bytes[index...].firstIndex(of: 0), pathEnd > index else { return nil }
        let executablePath = String(decoding: bytes[index..<pathEnd], as: UTF8.self)
        index = pathEnd
        // Padding after the path.
        while index < bytes.count, bytes[index] == 0 { index += 1 }

        for _ in 0..<argumentCount {
            guard index < bytes.count, let end = bytes[index...].firstIndex(of: 0) else { return nil }
            index = end + 1
        }

        var environment: [String: String] = [:]
        while index < bytes.count {
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
            guard end > index else { break }
            let entry = String(decoding: bytes[index..<end], as: UTF8.self)
            if let separator = entry.firstIndex(of: "="), separator != entry.startIndex {
                let name = String(entry[..<separator])
                // The first definition is the one getenv returns.
                if environment[name] == nil {
                    environment[name] = String(entry[entry.index(after: separator)...])
                }
            }
            index = end + 1
        }
        return ProcessArguments(executablePath: executablePath, environment: environment)
    }
}

/// What makes one run of one program in one process slot distinct from every other.
struct ClaudeProcessIdentity: Hashable, Sendable {
    let pid: pid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64
    let name: String
}

/// Remembers whether a process is Claude, for as long as it is the same process. Polling runs off
/// the main thread, so every access is serialized.
final class ClaudeProcessVerdictCache: @unchecked Sendable {
    static let shared = ClaudeProcessVerdictCache()
    static let defaultCapacity = 256

    private struct Entry {
        var identity: ClaudeProcessIdentity
        var verdict: Bool
        var lastUse: UInt64
    }

    private let capacity: Int
    private let isAlive: @Sendable (pid_t) -> Bool
    private let lock = NSLock()
    private var entries: [pid_t: Entry] = [:]
    private var clock: UInt64 = 0

    init(
        capacity: Int = ClaudeProcessVerdictCache.defaultCapacity,
        isAlive: @escaping @Sendable (pid_t) -> Bool = ClaudeProcessVerdictCache.processExists
    ) {
        self.capacity = max(capacity, 1)
        self.isAlive = isAlive
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    func verdict(for identity: ClaudeProcessIdentity) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = entries[identity.pid], entry.identity == identity else { return nil }
        clock &+= 1
        entry.lastUse = clock
        entries[identity.pid] = entry
        return entry.verdict
    }

    /// One entry per pid, so a reused pid replaces the old process's entry. Past the capacity,
    /// entries for processes that have gone go first, then the least recently used.
    func record(_ verdict: Bool, for identity: ClaudeProcessIdentity) {
        lock.lock()
        defer { lock.unlock() }
        clock &+= 1
        entries[identity.pid] = Entry(identity: identity, verdict: verdict, lastUse: clock)
        guard entries.count > capacity else { return }

        for pid in entries.keys where pid != identity.pid && !isAlive(pid) {
            entries[pid] = nil
        }
        while entries.count > capacity,
              let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            entries[oldest] = nil
        }
    }

    @Sendable static func processExists(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0 || errno == EPERM
    }
}
