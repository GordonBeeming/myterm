import Foundation
import Security

public enum MacServerPermissionIdentity {
    public static let identifier = "com.gordonbeeming.myterm.server-permissions"
    public static let bundledPath = "Contents/Helpers/MyTerm.app"

    public static func installationDirectory(managed: Bool) -> URL {
        let support = managed
            ? URL(fileURLWithPath: "/Library/Application Support", isDirectory: true)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("MyTerm Server Identity", isDirectory: true)
    }

    public static func bundle(in directory: URL) -> URL {
        directory.appendingPathComponent("MyTerm.app", isDirectory: true)
    }

    public static func isTrustedBundle(_ url: URL) -> Bool {
        guard url.standardizedFileURL.path == url.resolvingSymlinksInPath().path,
              let requirement = try? SessionHostClientAuthentication.signingRequirement(
                identifier: identifier, team: "89DBN36T4T", production: true, requiresDeveloperIDIntermediate: true
              ) else { return false }
        var code: SecStaticCode?
        return SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess
            && code.map { SecStaticCodeCheckValidity($0, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess } == true
    }

    public static func launchdAssociation(managed: Bool) -> [String]? {
        let installed = bundle(in: installationDirectory(managed: managed))
        return isTrustedBundle(installed) ? [identifier] : nil
    }
}
