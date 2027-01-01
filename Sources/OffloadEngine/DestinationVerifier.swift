import Darwin
import Foundation
import OffloadCore

/// Re-read every required destination before erasing the corresponding card file.
public enum DestinationVerifier {
    struct Missing: LocalizedError {
        let paths: [String]
        var errorDescription: String? { "Missing destination files: " + paths.joined(separator: ", ") }
    }

    struct Proof: Sendable {
        let path: String
        let snapshot: WipeGate.LStatResult
        let changeSeconds: Int
        let changeNanoseconds: Int

        func validate() throws {
            var current = stat()
            guard lstat(path, &current) == 0,
                  current.st_ctimespec.tv_sec == changeSeconds,
                  current.st_ctimespec.tv_nsec == changeNanoseconds,
                  WipeGate.liveStat(path) == snapshot else {
                throw OffloadError(.destinationUnwritable("A verified backup changed before erasure."))
            }
        }
    }

    public static func verify(files: [FileRecord], root: String) async throws {
        _ = try await verify(files: files, root: root, tracker: nil)
    }

    static func verify(files: [FileRecord], root: String, tracker: VerificationTracker?,
                       deletions: DestinationDeletionStore? = nil, since: Date = .distantFuture) async throws -> [UUID: Proof] {
        guard !files.isEmpty else { throw OffloadError(.internalError("Empty destination manifest")) }
        var missing: Set<String> = []
        var proofs: [UUID: Proof] = [:]
        for file in files {
            guard file.state.recordsNASVerification, let expected = file.sourceHashHex, !expected.isEmpty else {
                throw OffloadError(.internalError("No recorded NAS verification/hash for \(file.relPath)"))
            }
            try Task.checkCancellation()
            tracker?.begin(file)
            var verified = false
            defer { tracker?.finish(file, verified: verified) }
            do {
                proofs[file.id] = try await verifyFile(file, root: root, expected: expected, deletions: deletions, since: since) {
                    tracker?.add($0, file: file.id)
                }
                verified = true
            } catch is Missing {
                missing.insert(file.destRelPath)
            }
        }
        if !missing.isEmpty { throw Missing(paths: missing.sorted()) }
        return proofs
    }

    static func verifyFile(_ file: FileRecord, root: String, expected: String,
                           deletions: DestinationDeletionStore?, since: Date,
                           progress: (@Sendable (Int) -> Void)? = nil) async throws -> Proof {
        let base = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath()
        let parts = file.destRelPath.components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
            throw OffloadError(.destinationUnwritable("Invalid destination: \(file.destRelPath)"))
        }
        let original = base.appendingPathComponent(file.destRelPath)
        guard original.deletingLastPathComponent().resolvingSymlinksInPath().path ==
                original.deletingLastPathComponent().path else {
            throw OffloadError(.destinationUnwritable("Changed destination directory: \(file.destRelPath)"))
        }
        let opened: (Int32, Proof)
        do {
            opened = try await ChunkedIO.blocking { try openBackup(original, file: file) }
        } catch is Missing {
            guard let found = try await deletions?.recovery(for: file, root: root, since: since) else {
                throw Missing(paths: [file.destRelPath])
            }
            opened = try await ChunkedIO.blocking {
                try openBackup(URL(fileURLWithPath: found.path), file: file, recovery: found)
            }
        }
        let (fd, proof) = opened
        defer { close(fd) }
        let hash = try await ChunkedIO.hashOpenFile(fd, noCache: true, progress: progress)
        guard hash == expected else {
            throw OffloadError(.hashMismatch(stage: "backup check: \(file.destRelPath)"))
        }
        try await ChunkedIO.blocking { try proof.validate() }
        return proof
    }

    private static func openBackup(_ path: URL, file: FileRecord,
                                   recovery: DestinationDeletionStore.Recovery? = nil) throws -> (Int32, Proof) {
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { throw Missing(paths: [file.destRelPath]) }
        guard fd >= 0 else { throw OffloadError.posix(errno, stage: "open backup for \(file.destRelPath)") }
        let snapshot = WipeGate.liveStat(path.path)
        var info = stat()
        guard let snapshot, snapshot.isRegularFile, snapshot.size == file.size, !snapshot.isSymlink,
              fstat(fd, &info) == 0, info.st_dev == snapshot.device, info.st_ino == snapshot.inode,
              recovery.map({ $0.device == info.st_dev && $0.inode == info.st_ino }) != false else {
            close(fd)
            throw OffloadError(.destinationUnwritable("Changed or invalid backup: \(file.destRelPath)"))
        }
        return (fd, Proof(path: path.path, snapshot: snapshot, changeSeconds: info.st_ctimespec.tv_sec,
                          changeNanoseconds: info.st_ctimespec.tv_nsec))
    }

    static func verifyRecoveredFile(_ file: FileRecord, root: String, expected: String,
                                    deletions: DestinationDeletionStore, since: Date) async throws {
        guard try await deletions.recovery(for: file, root: root, since: since) != nil else {
            throw Missing(paths: [file.destRelPath])
        }
        _ = try await verifyFile(file, root: root, expected: expected, deletions: deletions, since: since)
    }
}
