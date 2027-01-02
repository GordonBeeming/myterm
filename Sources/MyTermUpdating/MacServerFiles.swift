import Darwin
import Foundation

enum MacServerFiles {
    /// Compare paths returned by Darwin with paths retained by Foundation and launchd.
    /// Only macOS's system aliases are equivalent. Other symlinks and parent paths stay distinct.
    static func comparisonPath(_ path: String) -> String {
        for alias in ["/private/tmp", "/private/var", "/private/etc"]
            where path == alias || path.hasPrefix(alias + "/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        comparisonPath(lhs) == comparisonPath(rhs)
    }

    static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw system("inspect \(url.lastPathComponent)")
    }

    @discardableResult
    static func check(_ url: URL, owner: uid_t, type: mode_t, forbidden: mode_t) throws -> stat {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw system("inspect \(url.lastPathComponent)") }
        guard info.st_uid == owner, info.st_mode & S_IFMT == type,
              info.st_mode & forbidden == 0, type != S_IFREG || info.st_nlink == 1 else {
            throw MacServerError("Unsafe ownership, permissions or file type for \(url.lastPathComponent). Use repair --action permissions.")
        }
        return info
    }

    static func directory(_ url: URL, owner: uid_t, group: gid_t, mode: mode_t = 0o700,
                          create: Bool = true) throws {
        if create {
            if mkdir(url.path, mode) == 0 {
                guard chmod(url.path, mode) == 0 else { throw system("set \(url.lastPathComponent) permissions") }
                if (owner != geteuid() || geteuid() == 0), chown(url.path, owner, group) != 0 {
                    throw system("assign \(url.lastPathComponent) to the server owner")
                }
            } else if errno != EEXIST {
                throw system("create \(url.lastPathComponent)")
            }
        }
        let info = try check(url, owner: owner, type: S_IFDIR, forbidden: 0o777 & ~mode)
        if owner == 0 {
            if create, (info.st_mode & 0o777 != mode || info.st_gid != group),
               try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty {
                try requireNoACL(url)
                guard chown(url.path, 0, group) == 0, chmod(url.path, mode) == 0 else {
                    throw system("finish securing the managed installation directory")
                }
                return
            }
            guard info.st_mode & 0o777 == mode, info.st_gid == group else {
                throw MacServerError("The managed installation directory requires root:wheel ownership and the configured permissions.")
            }
            try requireNoACL(url)
        }
    }

    static func requireNoACL(_ url: URL) throws {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else {
            if errno == ENOENT { return }
            throw system("inspect access controls")
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        let result = acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry)
        if result == 0 {
            throw MacServerError("A managed installation path has additional access controls. Use a root-controlled directory.")
        }
        guard errno == EINVAL || errno == ENOENT else { throw system("inspect access controls") }
    }

    static func payload(_ url: URL, owner: uid_t, mode: mode_t) throws {
        let info = try check(url, owner: owner, type: S_IFREG, forbidden: 0o777 & ~mode)
        guard info.st_mode & 0o7777 == mode, owner != 0 || info.st_gid == 0 else {
            throw MacServerError("The installed tool has unsafe permissions. Run repair --action payload.")
        }
        if owner == 0 { try requireNoACL(url) }
        guard MacServerProvenance.isBundledServer(url) else { return }
        // Inside the server bundle the executable is only as trustworthy as every directory above it.
        var directory = url.deletingLastPathComponent()
        for _ in 0..<3 {
            let info = try check(directory, owner: owner, type: S_IFDIR, forbidden: 0o777 & ~mode)
            guard info.st_mode & 0o7777 == mode, owner != 0 || info.st_gid == 0 else {
                throw MacServerError("The installed server bundle has unsafe permissions. Run repair --action payload.")
            }
            if owner == 0 { try requireNoACL(directory) }
            directory.deleteLastPathComponent()
        }
    }

    /// Copy a signed bundle without owner, ACLs or extended attributes from the source, so a
    /// user-owned app never lends its ownership to a privileged installation. Every entry then
    /// gets the payload's owner and mode, keeping the executable bit only where the source had it.
    static func copyBundle(from source: URL, to target: URL, owner: uid_t, group: gid_t, mode: mode_t) throws {
        try ApplicationUpdate.run("/usr/bin/ditto", ["--noextattr", "--noacl", source.path, target.path])
        guard let entries = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil, options: []) else {
            throw MacServerError("Could not read the copied server bundle.")
        }
        for url in [target] + entries.compactMap({ $0 as? URL }) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw system("inspect \(url.lastPathComponent)") }
            let entryMode: mode_t
            switch info.st_mode & S_IFMT {
            case S_IFDIR: entryMode = mode
            case S_IFREG: entryMode = info.st_mode & 0o111 != 0 ? mode : mode & 0o666
            default: throw MacServerError("The server bundle contains a link or special file.")
            }
            if owner != geteuid() || geteuid() == 0, lchown(url.path, owner, group) != 0 {
                throw system("assign \(url.lastPathComponent) to the server owner")
            }
            guard chmod(url.path, entryMode) == 0 else { throw system("set \(url.lastPathComponent) permissions") }
        }
    }

    /// Read bytes into a fresh inode so the source owner, ACLs and extended attributes
    /// never cross from a user-owned app to a privileged installation.
    static func copyExecutable(from source: URL, to target: URL, mode: mode_t) throws {
        let sourceFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else { throw system("open the sealed executable") }
        defer { close(sourceFD) }
        let targetFD = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard targetFD >= 0 else { throw system("create the installed executable") }
        defer { close(targetFD) }
        guard fcopyfile(sourceFD, targetFD, nil, UInt32(COPYFILE_DATA)) == 0,
              geteuid() != 0 || fchown(targetFD, 0, 0) == 0,
              fchmod(targetFD, mode) == 0, fsync(targetFD) == 0 else {
            throw system("copy and sync the verified executable")
        }
    }

    static func syncDirectory(_ url: URL) throws {
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw system("open the installation directory") }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw system("sync the installation directory") }
    }

    static func finishOwnerDirectory(_ url: URL, owner: uid_t, group: gid_t) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw system("inspect the instance directory") }
        if info.st_uid == owner { return }
        guard geteuid() == 0, info.st_uid == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o077 == 0,
              try FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty else {
            throw MacServerError("The instance directory belongs to another account or contains existing state. Its ownership was kept.")
        }
        try requireNoACL(url)
        guard chmod(url.path, 0o700) == 0, chown(url.path, owner, group) == 0 else {
            throw system("finish assigning the instance directory")
        }
    }

    static func requireManagedSource(_ app: URL) throws {
        let canonical = app.resolvingSymlinksInPath()
        guard canonical.path == app.standardizedFileURL.path else {
            throw MacServerError("Managed setup needs a verified read-only DMG or an app copied into an administrator-controlled directory.")
        }
        var filesystem = statfs()
        guard statfs(app.path, &filesystem) == 0 else { throw system("inspect the source volume") }
        if filesystem.f_flags & UInt32(MNT_RDONLY) != 0 { return }
        var directory = app
        while true {
            try check(directory, owner: 0, type: S_IFDIR, forbidden: 0o022)
            try requireNoACL(directory)
            if directory.path == "/" { break }
            directory.deleteLastPathComponent()
        }
    }

    static func repairDirectory(_ url: URL, owner: uid_t) throws {
        try check(url, owner: owner, type: S_IFDIR, forbidden: 0)
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw system("open repair directory") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == owner, fchmod(descriptor, 0o700) == 0 else {
            throw system("repair private permissions")
        }
    }

    static func lock(_ url: URL, owner: uid_t) throws -> Int32 {
        let fd = open(url.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw system("open installation lock") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == owner, info.st_mode & S_IFMT == S_IFREG,
              info.st_mode & 0o077 == 0, info.st_nlink == 1 else {
            close(fd)
            throw MacServerError("The installation lock is not private to its owner.")
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw MacServerError("Another operation is using this server instance. Wait and try again.")
        }
        return fd
    }

    /// Closing alone is not enough: a program being started at that moment holds a copy of the
    /// descriptor, and the lock with it, until it runs.
    static func unlock(_ lock: Int32) {
        _ = flock(lock, LOCK_UN)
        close(lock)
    }

    static func write(_ data: Data, to url: URL, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".myterm-\(UUID().uuidString)")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode)
        guard fd >= 0 else { throw system("create private installation record") }
        defer { _ = unlink(temporary.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw system("publish installation record") }
        try syncDirectory(url.deletingLastPathComponent())
    }

    static func removeIfPresent(_ url: URL) throws {
        if try exists(url) { try FileManager.default.removeItem(at: url) }
    }

    static func system(_ operation: String) -> MacServerError {
        let reason = String(cString: strerror(errno))
        return MacServerError("Could not \(operation). \(reason)")
    }
}
