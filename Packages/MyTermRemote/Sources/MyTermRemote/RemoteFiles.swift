import CryptoKit
import Foundation
import UniformTypeIdentifiers
import WebKit

/// Another server's files, read over the account.
public enum RemoteFiles {
    /// A whole file of the server, in parts.
    public typealias Read = @Sendable (_ path: String) -> AsyncThrowingStream<AccountFileChunk, Error>

    /// What the server answers when the path names a folder.
    public static let folderRefusal = "That is a folder."
    public static let maximumSize: Int64 = 100 * 1024 * 1024

    public enum Failure: LocalizedError, Equatable {
        case tooLarge
        case noFolder(String)

        public var errorDescription: String? {
            switch self {
            case .tooLarge: "The file is too large to open from another server. The limit is 100 MB."
            case .noFolder(let path): "MyTerm does not know which folder \(path) starts from."
            }
        }
    }

    /// A path as clicked, made whole with the pane's folder on the server. A leading "~/" is the
    /// server's to resolve.
    public static func absolutePath(_ path: String, relativeTo directory: String?) throws -> String {
        if path.hasPrefix("/") { return path }
        if path.hasPrefix("~/") { return "/" + path }
        guard let directory, directory.hasPrefix("/") else { throw Failure.noFolder(path) }
        return (directory as NSString).appendingPathComponent(path)
    }

    /// The path to ask the server for, from the path of a file address.
    public static func requestPath(_ path: String) -> String {
        path.hasPrefix("/~/") ? String(path.dropFirst()) : path
    }

    /// Hands over the file's parts in order. `size` is called before the first one.
    public static func stream(
        _ path: String, read: Read, size: (Int64) throws -> Void, part: (Data) throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        var started = false
        for try await chunk in read(path) {
            try Task.checkCancellation()
            if !started {
                guard chunk.size <= maximumSize else { throw Failure.tooLarge }
                try size(chunk.size)
                started = true
            }
            try part(chunk.data)
        }
        // A cancelled stream ends early without saying so.
        try Task.checkCancellation()
    }

    /// A read-only copy under the file's own name, for the viewers that open a file on this Mac.
    public static func download(_ path: String, serverID: String, read: Read, into root: URL) async throws -> URL {
        let key = SHA256.hash(data: Data("\(serverID)|\(path)".utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
        let folder = root.appendingPathComponent(key, isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let destination = folder.appendingPathComponent((path as NSString).lastPathComponent)
        var bytes = Data()
        try await stream(path, read: read, size: { bytes.reserveCapacity(Int($0)) },
                         part: { bytes.append($0) })
        // Edits would not reach the server, so an editor is told as much. The folder is closed too, or
        // an editor that saves by renaming a new file over this one would succeed and lose the edit.
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        if manager.fileExists(atPath: destination.path) {
            try manager.removeItem(at: destination)
        }
        try bytes.write(to: destination, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: destination.path)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        return destination
    }

    public static var cacheRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("myterm-server-files", isDirectory: true)
    }
}

/// What one tab may be served of its server's files: the folder of the document a person opened,
/// as `loadFileURL(_:allowingReadAccessTo:)` allows a local one. Nothing a page does widens it.
public struct RemoteFileAccess {
    /// Every document a person has opened in the tab, and its folder, for going back to one.
    private var opened: [String: String] = [:]
    private var folder: String?

    public init() {}

    public mutating func open(_ document: String) {
        let path = Self.resolved(document)
        let parent = (path as NSString).deletingLastPathComponent
        opened[path] = parent
        folder = parent
    }

    /// The folder a request has to stay inside, or nil when it is refused outright.
    public mutating func folder(for path: String, isDocument: Bool) -> String? {
        let path = Self.resolved(path)
        if isDocument, let own = opened[path] { folder = own }
        guard let folder, path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/") else { return nil }
        return folder
    }

    /// `.` and `..` taken out by name alone. Links are the server's to follow.
    private static func resolved(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/") where part != "." {
            if part == ".." { _ = parts.popLast() } else { parts.append(part) }
        }
        return "/" + parts.joined(separator: "/")
    }
}

/// Serves a browser tab of another server its files, so that a page and what it points at beside it
/// come from there.
@MainActor
public final class RemoteFileSchemeHandler: NSObject, WKURLSchemeHandler {
    public nonisolated static let scheme = "myterm-server-file"
    /// A local file page cannot fetch other files, so neither can one of these.
    private nonisolated static let policy = "connect-src http: https: ws: wss:"

    /// Reads a file the server is to serve only from inside `folder`.
    public typealias Read = @Sendable (_ path: String, _ folder: String)
        -> AsyncThrowingStream<AccountFileChunk, Error>

    public var access = RemoteFileAccess()
    private let read: Read
    private var running: [ObjectIdentifier: Task<Void, Never>] = [:]

    public init(read: @escaping Read) {
        self.read = read
    }

    public nonisolated static func url(for file: URL) -> URL? {
        var components = URLComponents(url: file, resolvingAgainstBaseURL: false)
        components?.scheme = scheme
        components?.host = "server"
        return components?.url
    }

    public nonisolated static func fileURL(for url: URL) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.scheme = "file"
        components?.host = ""
        return components?.url
    }

    public nonisolated static func mimeType(for path: String) -> String {
        let type = UTType(filenameExtension: (path as NSString).pathExtension)
        // WebKit would download markdown and source files rather than show them.
        if type?.conforms(to: .text) == true, type?.conforms(to: .html) != true,
           type?.conforms(to: .xml) != true {
            return "text/plain"
        }
        return type?.preferredMIMEType ?? "text/plain"
    }

    public func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        // A web page may not pull the server's files into itself.
        guard let url = task.request.url, let document = task.request.mainDocumentURL,
              document.scheme == Self.scheme,
              let folder = access.folder(for: url.path, isDocument: url.path == document.path) else {
            task.didFailWithError(URLError(.noPermissionsToReadFile, userInfo: [
                NSLocalizedDescriptionKey: "A page can only open files in its own folder on the server."]))
            return
        }
        let id = ObjectIdentifier(task)
        let path = RemoteFiles.requestPath(url.path)
        let folderPath = RemoteFiles.requestPath(folder)
        let mime = Self.mimeType(for: path)
        running[id] = Task { [weak self, read] in
            // Stopping a task cancels this one on the same actor, so a check right before each
            // call keeps WebKit from hearing about a task it has dropped.
            do {
                let within: RemoteFiles.Read = { read($0, folderPath) }
                try await RemoteFiles.stream(path, read: within, size: { size in
                    try Task.checkCancellation()
                    let type = mime.hasPrefix("text/") ? mime + "; charset=utf-8" : mime
                    guard let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": type, "Content-Length": String(size),
                                       "Content-Security-Policy": Self.policy]
                    ) else { throw URLError(.cannotParseResponse) }
                    task.didReceive(response)
                }, part: { data in
                    try Task.checkCancellation()
                    task.didReceive(data)
                })
                try Task.checkCancellation()
                task.didFinish()
            } catch {
                if !Task.isCancelled { task.didFailWithError(error) }
            }
            self?.running[id] = nil
        }
    }

    public func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
