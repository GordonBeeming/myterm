import Darwin
import Foundation
import MyTermUpdating
import OSLog

do {
    let args = Array(CommandLine.arguments.dropFirst())
    let output: Data?
    if args.count == 2, args[0] == "--poll-personal-updates" {
        output = try await MacServerManager.pollForPersonalUpdate(instance: args[1])
    } else {
        output = try MacServerManager().execute(args)
    }
    if let output { FileHandle.standardOutput.write(output + Data([10])) }
} catch {
    if CommandLine.arguments.dropFirst().first == "--service-entry" {
        Logger(subsystem: "com.gordonbeeming.myterm", category: "server-installation")
            .error("Server startup failed. \(error.localizedDescription, privacy: .private)")
    }
    if CommandLine.arguments.dropFirst().first == "--poll-personal-updates" {
        Logger(subsystem: "com.gordonbeeming.myterm", category: "server-updates")
            .error("Automatic server update failed. \(error.localizedDescription, privacy: .private)")
    }
    FileHandle.standardError.write(Data("MyTerm server: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
