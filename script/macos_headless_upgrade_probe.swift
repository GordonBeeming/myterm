import Darwin
import Foundation
import Security

// The companion-generated source supplies this trial's one socket and working
// directory at compile time. The signed executable takes no arguments or input.
struct ProbeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw ProbeFailure(message) }
}

enum TransportFailure: Error {
    case disconnected
}

struct PeerVerificationFailure: Error, CustomStringConvertible {
    let description: String
}

struct WireFrame {
    let type: UInt8
    let payload: Data
}

func integer(_ data: Data.SubSequence) -> UInt64 {
    data.reduce(0) { ($0 << 8) | UInt64($1) }
}

func bytes<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
}

func bytes(_ id: UUID) -> Data {
    withUnsafeBytes(of: id.uuid) { Data($0) }
}

final class TerminalSocket {
    private let fd: Int32
    let peerPID: pid_t

    init() throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        try check(descriptor >= 0, "Could not open a Unix socket.")
        do {
            var address = sockaddr_un()
            let path = Array(trialSocket.utf8CString)
            try check(path.count <= MemoryLayout.size(ofValue: address.sun_path), "Socket path exceeds sockaddr_un.")
            address.sun_family = sa_family_t(AF_UNIX)
            let length = UInt8(MemoryLayout<sockaddr_un>.size)
            address.sun_len = length
            withUnsafeMutableBytes(of: &address.sun_path) { output in
                for (index, byte) in path.enumerated() { output[index] = UInt8(bitPattern: byte) }
            }
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(descriptor, $0, socklen_t(length))
                }
            }
            if result != 0, [ENOENT, ECONNREFUSED, ECONNRESET].contains(errno) {
                throw TransportFailure.disconnected
            }
            try check(result == 0, "Could not connect to the trial socket (errno \(errno)).")
            var noSignal: Int32 = 1
            try check(setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal,
                        socklen_t(MemoryLayout.size(ofValue: noSignal))) == 0, "Could not suppress SIGPIPE.")
            var timeout = timeval(tv_sec: 3, tv_usec: 0)
            for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
                try check(setsockopt(descriptor, SOL_SOCKET, option, &timeout,
                            socklen_t(MemoryLayout.size(ofValue: timeout))) == 0, "Could not bound socket IO.")
            }
            peerPID = try Self.authenticatedPeer(descriptor)
            fd = descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit { close(fd) }

    private static func authenticatedPeer(_ descriptor: Int32) throws -> pid_t {
        var identity = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: identity))
        let result = getsockopt(descriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &identity, &size)
        if result != 0, errno == ENOTCONN { throw TransportFailure.disconnected }
        try check(result == 0 && size == MemoryLayout.size(ofValue: identity), "Could not read the frontend audit token.")
        let pid = audit_token_to_pid(identity)
        try check(pid > 1 && audit_token_to_euid(identity) == geteuid(), "Unexpected frontend owner.")
        let token = withUnsafeBytes(of: &identity) { Data($0) }
        let expression = """
        anchor apple generic and identifier "com.gordonbeeming.myterm.local-terminal"
        and certificate leaf[subject.OU] = "89DBN36T4T"
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        """
        var requirement: SecRequirement?
        let requirementStatus = SecRequirementCreateWithString(expression as CFString, [], &requirement)
        try check(requirementStatus == errSecSuccess && requirement != nil, "Could not construct the frontend requirement.")
        var code: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: token] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            if kill(pid, 0) == -1, errno == ESRCH { throw TransportFailure.disconnected }
            throw PeerVerificationFailure(description: "Frontend did not satisfy the MyTerm Developer ID requirement.")
        }
        var staticCode: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? NSNumber,
              flags.uint32Value & SecCodeSignatureFlags.runtime.rawValue != 0 else {
            throw PeerVerificationFailure(description: "Frontend did not use hardened runtime.")
        }
        return pid
    }

    func send(_ type: UInt8, _ payload: Data = Data()) throws {
        let frame = Data([type]) + bytes(UInt32(payload.count)) + payload
        try frame.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { throw ProbeFailure("Missing frame bytes.") }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw TransportFailure.disconnected }
                offset += count
            }
        }
    }

    func receive() throws -> WireFrame {
        let header = try read(5)
        let length = Int(integer(header.dropFirst()))
        try check(length <= 65_536, "Invalid frame length.")
        guard let type = header.first else { throw ProbeFailure("Frame lacks a type.") }
        let payload = try read(length)
        if type == 0x83 { throw ProbeFailure("MyTerm rejected the trial: \(String(decoding: payload, as: UTF8.self))") }
        return WireFrame(type: type, payload: payload)
    }

    private func read(_ length: Int) throws -> Data {
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.read(fd, base.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw TransportFailure.disconnected }
                offset += count
            }
        }
        return data
    }
}

func emit(_ record: [String: Any]) throws {
    var json = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
    json.append(10)
    try FileHandle.standardOutput.write(contentsOf: json)
}

final class Probe {
    private let foreground = #"""
    set -eu
    test -t 0
    /bin/stty -echo
    printf '\033]7338;%s\007\n' "$MYTERM_STARTUP_TOKEN"
    printf 'foreground %s %s\n' "$$" "$(/usr/bin/tty)"
    counter=0
    while :; do
        counter=$((counter + 1))
        printf 'counter %s\n' "$counter"
        if IFS= read -r -t 1 input && [ "$input" = probe-input ]; then
            printf 'accepted probe-input\n'
        fi
    done
    """#
    private let session = UUID()
    private let client = UUID()
    private let token = UUID()
    private var sequence: UInt64 = 0
    private var shellPID: UInt64?
    private var controllerRevision: UInt64?
    private var counter = 0
    private var pendingLine = Data()
    private var foregroundSeen = false
    private var inputSent = false
    private var inputProven = false
    private var historyProven = false

    func run() throws {
        var connection = try TerminalSocket()
        try handshake(connection, resume: false)
        let end = ProcessInfo.processInfo.systemUptime + 300
        while ProcessInfo.processInfo.systemUptime < end {
            if historyProven && signal("finish") { return }
            do {
                let frame = try connection.receive()
                if frame.type == 0x84 {
                    try verifyControl(frame.payload)
                } else {
                    try apply(frame)
                }
                if signal("input"), !inputSent {
                    // The fixture disables terminal echo. Only the foreground command
                    // can emit the acknowledgment checked below.
                    try connection.send(3, Data("probe-input\n".utf8))
                    inputSent = true
                }
                if inputProven && !historyProven {
                    try verifyScrollback()
                    historyProven = true
                }
            } catch TransportFailure.disconnected {
                try emit(["event": "disconnected", "sequence": sequence, "counter": counter])
                connection = try reconnect(end: end)
            }
        }
        throw ProbeFailure("Trial timed out before post-activation input was acknowledged.")
    }

    private func reconnect(end: Double) throws -> TerminalSocket {
        let deadline = min(end, ProcessInfo.processInfo.systemUptime + 30)
        var lastFailure = "No frontend accepted a connection."
        while ProcessInfo.processInfo.systemUptime < deadline {
            do {
                let connection = try TerminalSocket()
                try handshake(connection, resume: true)
                return connection
            } catch TransportFailure.disconnected {
                lastFailure = "The frontend socket disconnected."
            } catch let error as PeerVerificationFailure {
                // The outgoing process can disappear between connect and SecCode
                // validation. Discard the socket before sending any protocol data.
                lastFailure = error.description
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw ProbeFailure("Could not reconnect to the same MyTerm instance. \(lastFailure)")
    }

    private func handshake(_ connection: TerminalSocket, resume: Bool) throws {
        let capability = Data("terminal-replay-v1".utf8)
        try connection.send(16, capability)
        let reply = try connection.receive()
        try check(reply.type == 0x89 && reply.payload == capability, "Server did not negotiate terminal replay.")
        let requestedSequence = sequence
        let sessionAndClient = bytes(session) + bytes(client)
        if resume {
            try connection.send(19, sessionAndClient + bytes(requestedSequence))
        } else {
            let launch: [String: Any] = [
                "shell": "/bin/bash",
                "arguments": ["--noprofile", "--norc", "-c", "/bin/bash --noprofile --norc -c \"$1\"; exit $?", "upgrade-shell", foreground],
                "cwd": trialDirectory,
                "environment": ["PATH": "/usr/bin:/bin", "MYTERM_STARTUP_TOKEN": token.uuidString],
                "columns": 80, "rows": 8, "cellWidth": 8, "cellHeight": 16, "scrollback": 1000
            ]
            try connection.send(17, sessionAndClient + JSONSerialization.data(withJSONObject: launch))
        }
        let ready = try connection.receive()
        try check(ready.type == 0x81 && ready.payload.count == 9 &&
                  integer(ready.payload.prefix(4)) == UInt64(connection.peerPID), "Unexpected frontend identity in attachment.")
        let attachedPID = integer(ready.payload.dropFirst(4).prefix(4))
        try check(attachedPID > 1 && (shellPID == nil || shellPID == attachedPID), "The shell process changed.")
        if resume { try check(ready.payload.last == 3, "The original shell is no longer ready.") }
        shellPID = attachedPID

        let control = try connection.receive()
        try check(control.type == 0x84, "Attachment did not report input control.")
        try verifyControl(control.payload)

        if resume {
            var frame = try connection.receive()
            while frame.type != 0x8c {
                try apply(frame)
                frame = try connection.receive()
            }
            try check(frame.payload.count == 8 && integer(frame.payload) == sequence, "Replay ended outside the observed sequence.")
        } else {
            sequence = try checkpoint(connection).sequence
        }
        try connection.send(13, bytes(sequence))
        try emit([
            "event": resume ? "resumed" : "attached", "sessionID": session.uuidString, "clientID": client.uuidString,
            "shellPID": attachedPID, "frontendPID": connection.peerPID, "fromSequence": requestedSequence,
            "sequence": sequence, "counter": counter, "controllerRevision": controllerRevision ?? 0
        ])
    }

    private func checkpoint(_ connection: TerminalSocket) throws -> (sequence: UInt64, data: Data) {
        let begin = try connection.receive()
        try check(begin.type == 0x86 && begin.payload.count == 12, "Missing terminal checkpoint.")
        let size = Int(integer(begin.payload.suffix(4)))
        try check((1...32 * 1024 * 1024).contains(size), "Checkpoint exceeds the protocol limit.")
        var data = Data()
        while data.count < size {
            let chunk = try connection.receive()
            try check(chunk.type == 0x87 && (1...size - data.count).contains(chunk.payload.count), "Invalid checkpoint chunk.")
            data.append(chunk.payload)
        }
        return (integer(begin.payload.prefix(8)), data)
    }

    private func verifyScrollback() throws {
        let observer = try TerminalSocket()
        let capability = Data("terminal-replay-v1".utf8)
        try observer.send(16, capability)
        let reply = try observer.receive()
        try check(reply.type == 0x89 && reply.payload == capability, "Observer could not negotiate terminal replay.")
        try observer.send(18, bytes(session) + bytes(UUID()))
        let ready = try observer.receive()
        try check(ready.type == 0x81 && ready.payload.count == 9 &&
                  integer(ready.payload.prefix(4)) == UInt64(observer.peerPID) &&
                  integer(ready.payload.dropFirst(4).prefix(4)) == shellPID, "Scrollback came from a different shell.")
        let control = try observer.receive()
        try check(control.type == 0x84, "Observer did not receive existing input control.")
        try verifyControl(control.payload)
        let snapshot = try checkpoint(observer)
        let decoded = try JSONDecoder().decode(ScreenCheckpoint.self, from: snapshot.data)
        try check(decoded.version == 3 && decoded.sequence == snapshot.sequence && snapshot.sequence >= sequence,
                  "The observer received a stale or unsupported checkpoint.")
        let lines = decoded.state.normal.lines
        try check(lines.count > decoded.state.rows, "The checkpoint contains no scrollback.")
        let history = try lines.dropLast(decoded.state.rows).map { try $0.text() }
        for marker in ["counter 1", "counter 2"] {
            try check(history.filter { $0 == marker }.count == 1, "Original scrollback marker is missing or duplicated.")
        }
        try observer.send(13, bytes(snapshot.sequence))
        try emit(["event": "scrollback", "sequence": snapshot.sequence, "lines": history.count])
    }

    private func verifyControl(_ payload: Data) throws {
        try check(payload.count == 25 && payload.prefix(16) == bytes(client) && payload.last == 1,
                  "The original client lost control.")
        let revision = integer(payload.dropFirst(16).prefix(8))
        // The owner accounts for transport disconnect and reattachment separately.
        try check(revision >= controllerRevision ?? 0, "The controller revision went backward.")
        controllerRevision = revision
    }

    private func apply(_ frame: WireFrame) throws {
        try check([0x8a, 0x8b].contains(frame.type) && frame.payload.count > 8, "Unexpected replay event.")
        let next = integer(frame.payload.prefix(8))
        try check(next == sequence + 1, "Terminal delivery has a gap or duplicate at \(next).")
        if frame.type == 0x8a {
            pendingLine.append(frame.payload.dropFirst(8))
            while let newline = pendingLine.firstIndex(of: 10) {
                let line = String(decoding: pendingLine.prefix(upTo: newline), as: UTF8.self)
                    .trimmingCharacters(in: .controlCharacters)
                pendingLine.removeSubrange(pendingLine.startIndex...newline)
                try observe(line, sequence: next)
            }
            try check(pendingLine.count <= 1024, "Unexpected unterminated fixture output.")
        }
        sequence = next
    }

    private func observe(_ line: String, sequence: UInt64) throws {
        if line.hasPrefix("foreground ") {
            let fields = line.split(separator: " ")
            guard fields.count == 3, !foregroundSeen, let pid = Int(fields[1]), pid > 1,
                  fields[2].hasPrefix("/dev/") else { throw ProbeFailure("Invalid or repeated foreground process.") }
            foregroundSeen = true
            try emit(["event": "foreground", "foregroundPID": pid, "tty": String(fields[2])])
        } else if line.hasPrefix("counter ") {
            let value = Int(line.dropFirst("counter ".count))
            try check(value == counter + 1, "Counter output has a gap or duplicate.")
            counter += 1
            try emit(["event": "counter", "value": counter, "sequence": sequence])
        } else if line == "accepted probe-input" {
            try check(inputSent && !inputProven, "Unexpected or duplicated input acknowledgment.")
            inputProven = true
            try emit(["event": "input", "sequence": sequence])
        }
    }

    private func signal(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: trialDirectory + "/" + name)
    }
}

private struct ScreenCheckpoint: Decodable {
    let version: Int
    let sequence: UInt64
    let state: State

    struct State: Decodable {
        let rows: Int
        let normal: Screen
    }

    struct Screen: Decodable {
        let lines: [Line]
    }

    struct Line: Decodable {
        let cells: Data

        func text() throws -> String {
            var pending = cells[...]
            var result = ""
            while !pending.isEmpty {
                // Packed cells encode column, repetitions, attributes, width, and UTF-8 length.
                try check(pending.count >= 13, "Truncated checkpoint cell.")
                let repetitions = Int(integer(pending.dropFirst(2).prefix(2)))
                let length = Int(integer(pending.dropFirst(9).prefix(4)))
                pending = pending.dropFirst(13)
                try check(length <= pending.count && (1...1000).contains(repetitions), "Invalid checkpoint cell.")
                result += String(repeating: String(decoding: pending.prefix(length), as: UTF8.self), count: repetitions)
                pending = pending.dropFirst(length)
            }
            return result.trimmingCharacters(in: .whitespaces)
        }
    }
}

do {
    try Probe().run()
} catch {
    try FileHandle.standardError.write(contentsOf: Data("Headless upgrade probe: \(error)\n".utf8))
    exit(1)
}
