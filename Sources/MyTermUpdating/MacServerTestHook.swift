#if MYTERM_TEST_SERVER_MANAGER
#if !DEBUG
#error("The test server manager must never be built for release.")
#endif
import Darwin
import Foundation

/// Lets a development build of the manager install a development server into a throwaway home,
/// so that every command and service entry can be run for real. Only
/// `script/test_standalone_server_end_to_end.sh` compiles it: a release cannot be notarized,
/// installed or run by a person.
///
/// A build that has it refuses to run without both settings, so it can never reach the real
/// home folder or register a job with launchd.
enum MacServerTestHook {
    static var home: URL { URL(fileURLWithPath: required("MYTERM_TEST_SERVER_HOME")) }
    static var launchctl: String { required("MYTERM_TEST_SERVER_LAUNCHCTL") }

    private static func required(_ name: String) -> String {
        guard let value = ProcessInfo.processInfo.environment[name], value.hasPrefix("/") else {
            FileHandle.standardError.write(Data("This test server manager needs \(name).\n".utf8))
            exit(78)
        }
        return value
    }

    /// A development signature has no publisher chain to pin, so only its integrity is checked.
    static func verifyExecutable(_ executable: URL) throws {
        try ApplicationUpdate.run("/usr/bin/codesign", ["--verify", "--strict", executable.path])
    }

    static func verifyApp(_ app: URL) throws -> MacServerProvenance.Manifest {
        let manifest = try MacServerProvenance.readManifest(app)
        let tools = app.appendingPathComponent("Contents/MacOS")
        try verify(tools.appendingPathComponent(MacServerProvenance.serverName), manifest: manifest)
        try verify(tools.appendingPathComponent(MacServerProvenance.managerName), manifest: manifest)
        return manifest
    }

    static func verify(_ tool: URL, manifest: MacServerProvenance.Manifest) throws {
        if tool.lastPathComponent == MacServerProvenance.managerName {
            try MacServerProvenance.checkManagerDigest(tool, manifest: manifest)
        } else {
            try MacServerProvenance.checkDigest(tool, manifest: manifest)
        }
        try verifyExecutable(tool)
    }
}
#endif
