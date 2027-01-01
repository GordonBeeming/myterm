import Darwin
import Foundation
import MyTermContinuity
import MyTermCore

/// `account` and `agent-hooks`: the instance's own installed server, run on the instance's own
/// folders, so that nobody has to know or type a path. A different folder is not an error the
/// server can report: it makes an account that the running server never reads.
struct MacServerCommand {
    static let accountFolder = "server-account"

    enum Kind: Equatable {
        case create, join, approve, status, devices, remove, conversations, agentHooks

        var serverName: String {
            switch self {
            case .create: "create-account"
            case .join: "join-account"
            case .remove: "remove-device"
            case .approve: "approve"
            case .status: "status"
            case .devices: "devices"
            case .conversations: "conversations"
            case .agentHooks: "agent-hooks"
            }
        }
    }

    static let usage = """
        Usage: MyTermServerManager account create|join --instance NAME [--name COMPUTER] [--relay URL]
               MyTermServerManager account approve REQUEST-ID --instance NAME   (asks for the 8-digit code)
               MyTermServerManager account status|devices --instance NAME
               MyTermServerManager account remove DEVICE-ID --instance NAME
               MyTermServerManager account conversations on|off --instance NAME
               MyTermServerManager agent-hooks install|remove|status claude|codex|antigravity|grok|all --instance NAME
        """

    let kind: Kind
    let instance: String
    let arguments: [String]
    let relay: String?
    let name: String?

    init(_ input: [String]) throws {
        var values: [String: String] = [:]
        var positional: [String] = []
        var pending = input.dropFirst().makeIterator()
        while let argument = pending.next() {
            guard argument.hasPrefix("--") else {
                positional.append(argument)
                continue
            }
            guard ["--instance", "--owner", "--relay", "--name"].contains(argument), values[argument] == nil,
                  let value = pending.next(), !value.hasPrefix("--") else { throw MacServerError(Self.usage) }
            values[argument] = value
        }
        guard values["--owner"] == nil else { throw Self.managedRefusal }
        guard let action = positional.first else { throw MacServerError(Self.usage) }
        let rest = Array(positional.dropFirst())
        let kind: Kind
        if input.first == "agent-hooks" {
            kind = .agentHooks
            guard ["install", "remove", "status"].contains(action), rest.count == 1,
                  ["claude", "codex", "antigravity", "grok", "all"].contains(rest[0]) else {
                throw MacServerError(Self.usage)
            }
            arguments = positional
        } else {
            switch action {
            case "create": kind = .create
            case "join": kind = .join
            case "approve": kind = .approve
            case "status": kind = .status
            case "devices": kind = .devices
            case "remove": kind = .remove
            case "conversations": kind = .conversations
            default: throw MacServerError(Self.usage)
            }
            switch kind {
            case .approve:
                guard rest.count == 1, rest[0].wholeMatch(of: /[A-Za-z0-9_-]{43}/) != nil else {
                    throw MacServerError("Give the request ID exactly as the new device shows it (43 characters).")
                }
            case .remove:
                guard rest.count == 1, rest[0].wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil else {
                    throw MacServerError("Give one device ID, as `account devices` lists it.")
                }
            case .conversations:
                guard rest == ["on"] || rest == ["off"] else { throw MacServerError(Self.usage) }
            default:
                guard rest.isEmpty else { throw MacServerError(Self.usage) }
            }
            arguments = rest
        }
        guard kind == .create || kind == .join || values["--relay"] == nil && values["--name"] == nil else {
            throw MacServerError(Self.usage)
        }
        guard let instance = values["--instance"], MacServerManager.Options.isInstanceName(instance) else {
            throw MacServerError("Choose --instance NAME using up to 32 lowercase letters, digits or hyphens.")
        }
        if let name = values["--name"], Self.serverName(from: name) != name {
            throw MacServerError("Choose a --name of up to 160 bytes, without control characters or surrounding spaces.")
        }
        if let relay = values["--relay"] {
            guard let url = URL(string: relay), url.scheme == "https", url.host?.isEmpty == false else {
                throw MacServerError("The --relay address must start with https://.")
            }
        }
        self.kind = kind
        self.instance = instance
        relay = values["--relay"]
        name = values["--name"]
    }

    static var managedRefusal: MacServerError {
        MacServerError("Accounts and agent hooks are not yet supported on a managed unattended server, because its account keys cannot be provisioned in the Keychain. Install a personal instance with --startup login and run this as that user.")
    }

    /// What the relay and the server accept, from whatever the computer calls itself.
    static func serverName(from raw: String) -> String {
        var name = ""
        for character in raw.trimmingCharacters(in: .whitespacesAndNewlines)
        where !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) {
            guard name.utf8.count + String(character).utf8.count <= 160 else { break }
            name.append(character)
        }
        return name.trimmingCharacters(in: .whitespaces)
    }

    static var computerName: String {
        let name = serverName(from: Host.current().localizedName ?? ProcessInfo.processInfo.hostName)
        return name.isEmpty ? "MyTerm server" : name
    }

    /// A release's own relay, which is also what the phone app of that channel offers.
    static func defaultRelay(_ channel: UpdateCheck.Channel) -> String {
        channel == .beta ? "https://myterm-relay-beta.gordonbeeming.dev" : "https://myterm-relay.gordonbeeming.dev"
    }

    static func serverArguments(_ command: MacServerCommand, state: URL, channel: UpdateCheck.Channel) -> [String] {
        if command.kind == .agentHooks { return ["agent-hooks"] + command.arguments }
        var result = ["enrollment", command.kind.serverName, state.appendingPathComponent(accountFolder).path]
        if command.kind == .create || command.kind == .join {
            result += ["--relay", command.relay ?? defaultRelay(channel), "--name", command.name ?? computerName]
        } else {
            result += command.arguments
        }
        return result
    }

    static func relayChoice(_ relay: String) -> String {
        switch relay {
        case "https://myterm-relay.gordonbeeming.dev": "the Production relay"
        case "https://myterm-relay-beta.gordonbeeming.dev": "the Beta relay"
        default: "Self-hosted with the address \(relay)"
        }
    }

    static func nextStep(_ command: MacServerCommand, relay: String, manager: String, running: Bool, startup: String) -> String {
        let quoted = manager.contains(" ") ? "\"\(manager)\"" : manager
        let start = running ? ""
            : "This server is not running yet. Start it with: \(quoted) \(startup == "manual" ? "run" : "start") --instance \(command.instance)\n"
        if command.kind == .join {
            return start + "Next: nothing to do on a phone that is already signed in to this account; this server appears there by itself. "
                + "A new phone signs in with the same passkey and is approved on the first server."
        }
        return start + "Next: on your phone open MyTerm, choose \(relayChoice(relay)), tap \"Sign in with a passkey\" and use the same passkey. "
            + "The phone shows a request ID and an 8-digit code. Run: \(quoted) account approve REQUEST-ID --instance \(command.instance)"
    }

    /// Runs the server with this terminal as its own, in this process group, so that prompts,
    /// Ctrl-C and SSH behave as if the server had been typed. `line` also sees what it prints.
    static func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    line: ((String) -> Void)?) throws -> Int32 {
        var descriptors: [Int32] = [-1, -1]
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw MacServerFiles.system("prepare the server command") }
        defer { posix_spawn_file_actions_destroy(&actions) }
        if line != nil {
            guard pipe(&descriptors) == 0 else { throw MacServerFiles.system("read the server command’s output") }
            posix_spawn_file_actions_adddup2(&actions, descriptors[1], STDOUT_FILENO)
            posix_spawn_file_actions_addclose(&actions, descriptors[0])
            posix_spawn_file_actions_addclose(&actions, descriptors[1])
        }
        var argv = ([executable.path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, executable.path, &actions, nil, &argv, &envp)
        if line != nil { close(descriptors[1]) }
        guard spawned == 0 else {
            if line != nil { close(descriptors[0]) }
            errno = spawned
            throw MacServerFiles.system("run the installed server")
        }
        if let line {
            var waiting = Data()
            var bytes = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(descriptors[0], &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                FileHandle.standardOutput.write(Data(bytes[0..<count]))
                waiting.append(contentsOf: bytes[0..<count])
                while let end = waiting.firstIndex(of: 10) {
                    line(String(decoding: waiting[waiting.startIndex..<end], as: UTF8.self))
                    waiting = Data(waiting[waiting.index(after: end)...])
                }
            }
            close(descriptors[0])
        }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            guard errno == EINTR else { throw MacServerFiles.system("wait for the server command") }
        }
        // A signal is reported in the low bits, an exit code above them.
        return status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }
}
