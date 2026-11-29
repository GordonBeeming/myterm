import Darwin
import Foundation
import MyTermUpdating
import OSLog

do {
    let manager = MacServerManager()
    if let output = try manager.execute(Array(CommandLine.arguments.dropFirst())) {
        FileHandle.standardOutput.write(output + Data([10]))
    }
} catch {
    if CommandLine.arguments.dropFirst().first == "--service-entry" {
        Logger(subsystem: "com.gordonbeeming.myterm", category: "server-installation")
            .error("Server startup failed. \(error.localizedDescription, privacy: .private)")
    }
    FileHandle.standardError.write(Data("MyTerm server: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
