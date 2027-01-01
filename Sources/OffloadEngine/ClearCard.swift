import Darwin
import Foundation
import OffloadCore

private let fseventsDirectory = ".fseventsd"

public struct ClearCardOffer: Equatable, Sendable {
    public let id: UUID
    public let sessionID: UUID
    public let card: CardInfo
    public let missingPaths: [String]
    public var missingPrimaryPaths: [String] = []
}

/// An explicit clear accepts only missing source opens from the failed transfer.
/// The original record, including its failures, is never rewritten to pass WipeGate.
struct ClearCardPlan: Sendable {
    let missingPaths: [String]
    let survivors: [FileRecord]
    let directories: Set<String>
    let missingPrimaryPaths: [String]

    init?(record: SessionRecord) {
        guard record.state == .doneWipeBlocked,
              let token = record.cardSessionToken, !token.isEmpty,
              record.wipeReport?.ran == false, record.wipeReport?.filesDeleted == 0 else { return nil }

        var paths: Set<String> = []
        var fileIDs: Set<UUID> = []
        var directories: Set<String> = []
        var missing: [String] = []
        var survivors: [FileRecord] = []
        for file in record.files {
            guard let parts = Self.pathParts(file.relPath),
                  parts.first != Paths.cardSessionMarkerName,
                  parts[0].caseInsensitiveCompare(fseventsDirectory) != .orderedSame,
                  paths.insert(file.relPath).inserted, fileIDs.insert(file.id).inserted else { return nil }
            var parent = ""
            for component in parts.dropLast() {
                parent = parent.isEmpty ? component : parent + "/" + component
                directories.insert(parent)
            }

            switch file.state {
            case .failed(.ioError(let code, let stage)) where code == ENOENT && stage == "open source":
                missing.append(file.relPath)
            case .nasVerified, .skippedDuplicate:
                guard file.size >= 0, file.mtime.timeIntervalSince1970.isFinite,
                      Self.pathParts(file.destRelPath) != nil,
                      let hash = file.sourceHashHex, hash.utf8.count == 64,
                      hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
                survivors.append(file)
            default:
                return nil
            }
        }
        let missingPrimary = Set(record.wipeReport?.missingPrimaryPaths ?? [])
        guard !survivors.isEmpty, paths.isDisjoint(with: directories),
              missing.isEmpty != missingPrimary.isEmpty,
              missingPrimary.isSubset(of: Set(survivors.map(\.destRelPath))) else { return nil }
        self.missingPaths = missing.sorted()
        self.missingPrimaryPaths = missingPrimary.sorted()
        self.survivors = survivors
        self.directories = directories
    }

    private static func pathParts(_ path: String) -> [String]? {
        let parts = path.components(separatedBy: "/")
        guard !path.utf8.contains(0),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts
    }
}

/// The descriptor is opened only for an explicit clear and retained through
/// deletion. Every write resolves relative to this directory on this device.
final class ClearCardSource: Sendable {
    private let root: Int32
    private let cardRoot: String
    private let inode: UInt64
    private let token: [UInt8]
    private let isCurrent: @Sendable () -> Bool
    let device: Int32

    init(cardRoot: String, token: String, isCurrent: @escaping @Sendable () -> Bool) throws {
        let tokenBytes = Array(token.utf8)
        guard !tokenBytes.isEmpty, tokenBytes.count <= 128, isCurrent() else {
            throw Self.blocked("The original card is no longer available for this transfer.")
        }
        let fd = open(cardRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OffloadError.posix(errno, stage: "open original card") }
        var st = stat()
        guard fstat(fd, &st) == 0 else {
            let code = errno
            close(fd)
            throw OffloadError.posix(code, stage: "identify original card")
        }
        self.root = fd
        self.cardRoot = cardRoot
        self.inode = st.st_ino
        self.device = st.st_dev
        self.token = tokenBytes
        self.isCurrent = isCurrent
        try validateCurrent()
    }

    deinit { close(root) }

    /// Read and hash every survivor before the first erasure claim.
    func prepare(plan: ClearCardPlan, tracker: VerificationTracker? = nil) async throws -> [WipeGate.PlannedDeletion] {
        let deletions = try inventory(plan: plan)
        for (file, deletion) in zip(plan.survivors, deletions) {
            try Task.checkCancellation()
            tracker?.begin(file)
            var verified = false
            defer { tracker?.finish(file, verified: verified) }
            let (parent, name) = try Wiper.openParent(root: cardRoot, relative: deletion.relativePath,
                                                     pinnedRoot: root, device: device)
            defer { close(parent) }
            let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw OffloadError.posix(errno, stage: "open surviving source") }
            defer { close(fd) }
            var before = stat(), after = stat(), named = stat()
            guard fstat(fd, &before) == 0, Self.fileInfo(before) == deletion.expected,
                  try await ChunkedIO.hashOpenFile(fd, noCache: true, progress: { tracker?.add($0, file: file.id) })
                      == deletion.sourceHash,
                  fstat(fd, &after) == 0, Self.fileInfo(after) == deletion.expected,
                  fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.fileInfo(named) == deletion.expected,
                  Self.sameTimes(before.st_ctimespec, after.st_ctimespec) else {
                throw Self.blocked("Source changed or could not be verified: \(deletion.relativePath).")
            }
            verified = true
        }
        return deletions
    }

    func execute(plan: ClearCardPlan, deletions: [WipeGate.PlannedDeletion], journal: Journal, sessionID: UUID,
                 validateBackup: @escaping @Sendable (UUID) throws -> Void = { _ in },
                 onProgress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> Wiper.Result {
        guard try inventory(plan: plan) == deletions else {
            throw Self.blocked("The card contents changed during verification.")
        }
        var result = await Wiper.execute(deletions: deletions, journal: journal, sessionID: sessionID, fileIDs: [:],
                                         pinnedCard: Wiper.PinnedCard(root: root, device: device, validate: { [self] in
                                             try validateCurrent()
                                         }, validateBackup: validateBackup), onProgress: onProgress)
        if result.stoppedEarly == nil {
            do {
                _ = try contents(allowed: [], directories: plan.directories)
            } catch {
                result.stoppedEarly = "The final card check could not confirm a clear card: \(error.localizedDescription)"
            }
        }
        return result
    }

    private func inventory(plan: ClearCardPlan) throws -> [WipeGate.PlannedDeletion] {
        let files = try contents(allowed: Set(plan.survivors.map(\.relPath)), directories: plan.directories)
        return try plan.survivors.map { file in
            guard let found = files[file.relPath], found.size == file.size,
                  abs(found.mtime.timeIntervalSince(file.mtime)) <= 2 else {
                throw Self.blocked("Surviving source is missing or changed: \(file.relPath).")
            }
            return WipeGate.PlannedDeletion(fileID: file.id, absolutePath: cardRoot + "/" + file.relPath,
                                            cardRoot: cardRoot, relativePath: file.relPath, expected: found,
                                            sourceHash: file.sourceHashHex)
        }
    }

    private func contents(allowed: Set<String>, directories: Set<String>) throws -> [String: WipeGate.LStatResult] {
        try validateCurrent()
        var files: [String: WipeGate.LStatResult] = [:]
        try collect(directory: root, prefix: "", allowed: allowed, directories: directories, files: &files)
        try validateCurrent()
        return files
    }

    private func collect(directory: Int32, prefix: String, allowed: Set<String>, directories: Set<String>,
                         files: inout [String: WipeGate.LStatResult]) throws {
        try Task.checkCancellation()
        // A separate open file description gives each scan its own directory position.
        let scanFD = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard scanFD >= 0 else { throw OffloadError.posix(errno, stage: "open card inventory") }
        guard let stream = fdopendir(scanFD) else {
            let code = errno
            close(scanFD)
            throw OffloadError.posix(code, stage: "read card inventory")
        }
        defer { closedir(stream) }
        var before = stat(), after = stat()
        guard fstat(directory, &before) == 0, before.st_dev == device else {
            throw Self.blocked("A card directory is unavailable or on another volume.")
        }

        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw OffloadError.posix(errno, stage: "read card inventory") }
                break
            }
            let nameLength = MemoryLayout.size(ofValue: entry.pointee.d_name)
            guard let name = withUnsafePointer(to: &entry.pointee.d_name, {
                $0.withMemoryRebound(to: CChar.self, capacity: nameLength) { String(validatingUTF8: $0) }
            }) else { throw Self.blocked("A card filename could not be read.") }
            if name == "." || name == ".." { continue }
            if prefix.isEmpty && name == Paths.cardSessionMarkerName { continue }

            let relative = prefix + name
            var st = stat()
            guard fstatat(directory, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw OffloadError.posix(errno, stage: "inspect \(relative) on card")
            }
            guard st.st_dev == device else { throw Self.blocked("Another volume is mounted at \(relative).") }
            if prefix == fseventsDirectory + "/" {
                // macOS creates this metadata on mounted cards. Inspect its shape only
                // and leave the directory and its files out of the erasure manifest.
                guard Self.isFSEventsFileName(name), (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else {
                    throw Self.blocked("Unexpected content on the card: \(relative).")
                }
            } else if (st.st_mode & S_IFMT) == S_IFDIR,
                      directories.contains(relative) || relative == fseventsDirectory {
                let child = openat(directory, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw OffloadError.posix(errno, stage: "open \(relative) on card") }
                defer { close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, opened.st_dev == device, opened.st_ino == st.st_ino else {
                    throw Self.blocked("Card directory changed: \(relative).")
                }
                try collect(directory: child, prefix: relative + "/", allowed: allowed, directories: directories, files: &files)
            } else if allowed.contains(relative), let info = Self.fileInfo(st),
                      files.updateValue(info, forKey: relative) == nil {
                continue
            } else {
                throw Self.blocked("Unexpected content on the card: \(relative).")
            }
        }
        guard fstat(directory, &after) == 0,
              Self.sameTimes(before.st_mtimespec, after.st_mtimespec),
              Self.sameTimes(before.st_ctimespec, after.st_ctimespec) else {
            throw Self.blocked("The card directory changed during inspection.")
        }
    }

    private func validateCurrent() throws {
        try Task.checkCancellation()
        var live = stat()
        var volume = statfs()
        guard isCurrent(), lstat(cardRoot, &live) == 0, (live.st_mode & S_IFMT) == S_IFDIR,
              live.st_dev == device, live.st_ino == inode else {
            throw Self.blocked("The original card is no longer mounted in the same insertion.")
        }

        guard fstatfs(root, &volume) == 0, (volume.f_flags & UInt32(MNT_RDONLY)) == 0 else {
            throw Self.blocked("The original card is read-only or unavailable.")
        }

        let marker = Paths.cardSessionMarkerName
        let fd = openat(root, marker, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.blocked("The original session marker is missing or unreadable.") }
        defer { close(fd) }
        var st = stat(), named = stat()
        var data = [UInt8](repeating: 0, count: token.count)
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_dev == device,
              st.st_nlink == 1, st.st_size == Int64(token.count),
              data.withUnsafeMutableBytes({ pread(fd, $0.baseAddress, $0.count, 0) }) == data.count,
              data == token,
              fstatat(root, marker, &named, AT_SYMLINK_NOFOLLOW) == 0,
              named.st_dev == device, named.st_ino == st.st_ino,
              Self.sameTimes(st.st_mtimespec, named.st_mtimespec),
              Self.sameTimes(st.st_ctimespec, named.st_ctimespec) else {
            throw Self.blocked("The card does not carry the original session marker.")
        }
    }

    private static func isFSEventsFileName(_ name: String) -> Bool {
        if name == "fseventsd-uuid" || name == "no_log" { return true }
        return name.utf8.count == 16 && name.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    private static func fileInfo(_ st: stat) -> WipeGate.LStatResult? {
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else { return nil }
        let mtime = Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9)
        return WipeGate.LStatResult(isRegularFile: true, isSymlink: false, isDirectory: false,
                                   size: Int64(st.st_size), mtime: mtime, device: st.st_dev, inode: st.st_ino)
    }

    private static func sameTimes(_ lhs: timespec, _ rhs: timespec) -> Bool {
        lhs.tv_sec == rhs.tv_sec && lhs.tv_nsec == rhs.tv_nsec
    }

    private static func blocked(_ detail: String) -> ClearCardSourceError { ClearCardSourceError(detail: detail) }
}

private struct ClearCardSourceError: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }
}
