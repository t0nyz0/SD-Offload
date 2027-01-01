import Darwin
import Foundation
import OffloadCore

/// Fresh read-back evidence for the manual clear. All filesystem access here is read-only.
struct ClearCardDestinations: Sendable {
    private let config: AppConfig
    private let primary: Root
    private let secondary: Root?
    private let staging: Root
    private let recordedNASMount: String?

    init(record: SessionRecord, config: AppConfig, card: CardInfo, sourceDevice: Int32) throws {
        guard record.nasRootPath == config.nasRootPath,
              record.stagingRootPath == config.stagingRootPath,
              record.secondaryDestPath == config.secondaryDestPath else {
            throw Self.blocked("A backup or staging location changed since this transfer.")
        }
        let primary = try Root(config.nasRootPath)
        let secondary = try config.secondaryDestPath.map(Root.init)
        let staging = try Root(config.stagingRootPath)
        let cardRoot = Root.canonicalPath(card.mountPath)
        let roots = [primary, staging] + [secondary].compactMap { $0 }
        guard roots.allSatisfy({ $0.device != sourceDevice && !Self.overlap($0.path, cardRoot) }) else {
            throw Self.blocked("A backup or staging location overlaps the selected card.")
        }
        if let secondary {
            let sameDirectory = primary.device == secondary.device && primary.inode == secondary.inode
            guard !sameDirectory, !Self.overlap(primary.path, secondary.path),
                  !primary.mount.isAlternateMount(of: secondary.mount) else {
                throw Self.blocked("The primary and second backup locations overlap.")
            }
        }
        self.config = config
        self.primary = primary
        self.secondary = secondary
        self.staging = staging
        self.recordedNASMount = record.nasMntFromName
        try validateNAS()
    }

    /// Reopen the recorded directories so mount or root replacement blocks the clear.
    func validate() throws {
        try validateNAS()
        for root in [primary, staging] + [secondary].compactMap({ $0 }) {
            let fd = try root.openVerified()
            close(fd)
        }
    }

    func verify(files: [FileRecord], tracker: VerificationTracker,
                missingPrimaryPaths: Set<String> = []) async throws -> VerifiedCopies {
        guard !files.isEmpty else { throw Self.blocked("There are no verified files to check.") }
        let existing = files.filter { !missingPrimaryPaths.contains($0.destRelPath) }
        let missing = Dictionary(uniqueKeysWithValues: files.filter { missingPrimaryPaths.contains($0.destRelPath) }
            .map { ($0.id, $0.destRelPath) })
        try await ChunkedIO.blocking { try primary.verifyMissing(missing.values) }
        let first = try await verify(existing, at: primary, tracker: tracker, label: "Checking NAS copies")
        let second: [UUID: FileProof]
        if let secondary {
            second = try await verify(files, at: secondary, tracker: tracker, label: "Checking second backup")
            if primary.device == secondary.device {
                // Compare across roots so repeated manifest entries within a backup remain valid.
                let primaryInodes = Set(first.values.map(\.snapshot.inode))
                if let alias = second.values.first(where: { primaryInodes.contains($0.snapshot.inode) }) {
                    throw Self.blocked("The NAS and second backup for \(alias.path) refer to the same file.")
                }
            }
        } else {
            second = [:]
        }
        return VerifiedCopies(destinations: self, primaryFiles: first, secondaryFiles: second, missingPrimaryFiles: missing)
    }

    private func validateNAS() throws {
        let health = NASLocator.evaluate(config: config)
        guard health == .healthy else { throw Self.blocked("NAS is unavailable (\(health.summary)).") }
        if let recordedNASMount, primary.mount.source != recordedNASMount {
            throw Self.blocked("A different NAS share is mounted.")
        }
    }

    private func verify(_ files: [FileRecord], at root: Root, tracker: VerificationTracker,
                        label: String) async throws -> [UUID: FileProof] {
        tracker.reset(files: files, label: label)
        let rootFD = try await ChunkedIO.blocking { try root.openVerified() }
        defer { close(rootFD) }
        var proofs: [UUID: FileProof] = [:]
        for file in files {
            try Task.checkCancellation()
            guard proofs[file.id] == nil, file.state.recordsNASVerification,
                  let hash = file.sourceHashHex, !hash.isEmpty else {
                throw Self.blocked("No saved backup checksum for \(file.relPath).")
            }
            let path = file.destRelPath
            tracker.begin(file)
            var verified = false
            defer { tracker.finish(file, verified: verified) }
            let fd = try await ChunkedIO.blocking { try root.openFile(path, under: rootFD) }
            defer { close(fd) }
            let expected = try await ChunkedIO.blocking { try FileSnapshot(fd, rootDevice: root.device, path: path) }
            guard expected.size == file.size,
                  try await ChunkedIO.hashOpenFile(fd, noCache: true, progress: { tracker.add($0, file: file.id) }) == hash,
                  try await ChunkedIO.blocking({ try FileSnapshot(fd, rootDevice: root.device, path: path) }) == expected else {
                throw Self.blocked("Backup contents changed or failed verification: \(path).")
            }
            proofs[file.id] = FileProof(path: path, snapshot: expected)
            verified = true
        }
        return proofs
    }

    struct VerifiedCopies: Sendable {
        private let destinations: ClearCardDestinations
        private let primaryFiles: [UUID: FileProof]
        private let secondaryFiles: [UUID: FileProof]
        private let missingPrimaryFiles: [UUID: String]

        fileprivate init(destinations: ClearCardDestinations, primaryFiles: [UUID: FileProof],
                         secondaryFiles: [UUID: FileProof], missingPrimaryFiles: [UUID: String]) {
            self.destinations = destinations
            self.primaryFiles = primaryFiles
            self.secondaryFiles = secondaryFiles
            self.missingPrimaryFiles = missingPrimaryFiles
        }

        /// Check that the names still refer to the files just read, even when the
        /// share stays mounted and a backup is replaced during a lengthy read-back.
        func validate() throws {
            try destinations.validate()
            try validate(primaryFiles.values, at: destinations.primary)
            try destinations.primary.verifyMissing(missingPrimaryFiles.values)
            if let secondary = destinations.secondary { try validate(secondaryFiles.values, at: secondary) }
            try destinations.validate()
        }

        /// Check one file's backups before the corresponding source is unlinked.
        func validate(fileID: UUID) throws {
            try destinations.validate()
            if let primary = primaryFiles[fileID] {
                try validate([primary], at: destinations.primary)
            } else if let path = missingPrimaryFiles[fileID] {
                try destinations.primary.verifyMissing([path])
            } else {
                throw ClearCardDestinations.blocked("There is no fresh NAS verification for this file.")
            }
            if let secondary = destinations.secondary {
                guard let file = secondaryFiles[fileID] else {
                    throw ClearCardDestinations.blocked("There is no fresh second-backup verification for this file.")
                }
                try validate([file], at: secondary)
            }
        }

        private func validate(_ files: some Sequence<FileProof>, at root: Root) throws {
            let rootFD = try root.openVerified()
            defer { close(rootFD) }
            for file in files {
                try Task.checkCancellation()
                let fd = try root.openFile(file.path, under: rootFD)
                defer { close(fd) }
                guard try FileSnapshot(fd, rootDevice: root.device, path: file.path) == file.snapshot else {
                    throw ClearCardDestinations.blocked("A backup changed after verification: \(file.path).")
                }
            }
        }
    }

    private static func overlap(_ left: String, _ right: String) -> Bool {
        let a = URL(fileURLWithPath: left).pathComponents
        let b = URL(fileURLWithPath: right).pathComponents
        return zip(a, b).allSatisfy { $0.0.caseInsensitiveCompare($0.1) == .orderedSame }
    }

    private static func blocked(_ detail: String) -> CocoaError {
        CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: detail])
    }

    private struct Root: Sendable {
        let configuredPath: String
        let path: String
        let device: Int32
        let inode: UInt64
        let mount: Mount

        init(_ configuredPath: String) throws {
            guard configuredPath.hasPrefix("/"), !configuredPath.utf8.contains(0) else {
                throw ClearCardDestinations.blocked("Invalid backup or staging location.")
            }
            let path = Self.canonicalPath(configuredPath)
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw ClearCardDestinations.blocked("Cannot open \(configuredPath).") }
            defer { close(fd) }
            var metadata = stat()
            guard fstat(fd, &metadata) == 0 else {
                throw ClearCardDestinations.blocked("Cannot identify \(configuredPath).")
            }
            self.configuredPath = configuredPath
            self.path = path
            device = metadata.st_dev
            inode = metadata.st_ino
            mount = try Mount(fd, path: path)
        }

        static func canonicalPath(_ path: String) -> String {
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }

        func openVerified() throws -> Int32 {
            let blocked = ClearCardDestinations.blocked("Backup or staging location changed: \(configuredPath).")
            guard Self.canonicalPath(configuredPath) == path else { throw blocked }
            let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw blocked }
            do {
                var metadata = stat()
                guard fstat(fd, &metadata) == 0, metadata.st_dev == device, metadata.st_ino == inode,
                      try Mount(fd, path: path) == mount else { throw blocked }
                return fd
            } catch {
                close(fd)
                throw error
            }
        }

        func verifyMissing(_ paths: some Sequence<String>) throws {
            let fd = try openVerified()
            defer { close(fd) }
            for path in paths {
                do {
                    let existing = try openFile(path, under: fd)
                    close(existing)
                    throw ClearCardDestinations.blocked("A listed missing NAS file reappeared: \(path).")
                } catch is DestinationVerifier.Missing {
                    continue
                }
            }
        }

        func openFile(_ relativePath: String, under rootFD: Int32) throws -> Int32 {
            let blocked = ClearCardDestinations.blocked("Missing or invalid backup: \(relativePath).")
            let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let name = parts.last,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.utf8.contains(0) }) else {
                throw blocked
            }
            var parent = dup(rootFD)
            guard parent >= 0 else { throw blocked }
            defer { close(parent) }
            for component in parts.dropLast() {
                let next = openat(parent, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0, errno == ENOENT { throw DestinationVerifier.Missing(paths: [relativePath]) }
                guard next >= 0 else { throw blocked }
                close(parent)
                parent = next
                var metadata = stat()
                guard fstat(parent, &metadata) == 0, metadata.st_dev == device else { throw blocked }
            }
            let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0, errno == ENOENT { throw DestinationVerifier.Missing(paths: [relativePath]) }
            guard fd >= 0 else { throw blocked }
            return fd
        }
    }

    private struct Mount: Equatable, Sendable {
        let source: String
        let point: String
        let fsIDFirst: Int32
        let fsIDSecond: Int32

        init(_ fd: Int32, path: String) throws {
            var info = statfs()
            guard fstatfs(fd, &info) == 0 else {
                throw ClearCardDestinations.blocked("Cannot identify the volume for \(path).")
            }
            source = withUnsafeBytes(of: info.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            point = withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            fsIDFirst = info.f_fsid.val.0
            fsIDSecond = info.f_fsid.val.1
        }

        func isAlternateMount(of other: Mount) -> Bool {
            point != other.point && sourceWithoutSMBAccount == other.sourceWithoutSMBAccount
        }

        private var sourceWithoutSMBAccount: String {
            guard source.hasPrefix("//"), var share = URLComponents(string: "smb:" + source),
                  share.host != nil else { return source }
            share.user = nil
            share.password = nil
            if share.port == nil { share.port = 445 }
            return share.string?.lowercased() ?? source
        }
    }

    fileprivate struct FileProof: Sendable {
        let path: String
        let snapshot: FileSnapshot
    }

    fileprivate struct FileSnapshot: Equatable, Sendable {
        let inode: UInt64
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ fd: Int32, rootDevice: Int32, path: String) throws {
            var metadata = stat()
            guard fstat(fd, &metadata) == 0, (metadata.st_mode & S_IFMT) == S_IFREG,
                  metadata.st_dev == rootDevice else {
                throw ClearCardDestinations.blocked("Backup is not a regular file on the expected volume: \(path).")
            }
            inode = metadata.st_ino
            size = metadata.st_size
            modifiedSeconds = metadata.st_mtimespec.tv_sec
            modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
            changedSeconds = metadata.st_ctimespec.tv_sec
            changedNanoseconds = metadata.st_ctimespec.tv_nsec
        }
    }
}
