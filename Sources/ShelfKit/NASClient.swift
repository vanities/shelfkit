import AMSMB2
import Foundation
import os

/// One file or folder in a share's listing.
public struct NASEntry: Hashable, Sendable {
    public var name: String
    /// Relative to the server's library root.
    public var relativePath: String
    public var isDirectory: Bool
    public var size: Int64
    public var modifiedAt: Date?

    public init(name: String, relativePath: String, isDirectory: Bool, size: Int64, modifiedAt: Date?) {
        self.name = name
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
    }
}

public enum NASError: LocalizedError {
    case invalidServer
    case unreachable(server: String, underlying: String)
    /// The server answered and turned the login down, or (with a share) access to the share.
    case refused(server: String, share: String?, underlying: String)
    /// The server answered and has no share by that name.
    case noSuchShare(server: String, share: String, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .invalidServer:
            "The server address isn't valid."
        case .unreachable(let server, let underlying):
            "Couldn't reach \(server). Make sure this device is on the same network (or VPN) as your NAS. (\(underlying))"
        case .refused(let server, let share?, let underlying):
            "\(server) refused the login or access to the share \"\(share)\". Check the username, password and share name. (\(underlying))"
        case .refused(let server, nil, let underlying):
            "\(server) refused the login. Check the username and password. (\(underlying))"
        case .noSuchShare(let server, let share, let underlying):
            "\(server) has no share named \"\(share)\". Check the share name. (\(underlying))"
        }
    }

    /// For log lines: which of these a failure was taken for.
    var kind: String {
        switch self {
        case .invalidServer: "invalid server"
        case .unreachable: "unreachable"
        case .refused: "refused"
        case .noSuchShare: "no such share"
        }
    }

    /// What a failed connection to `server` means, from the POSIX code AMSMB2 throws — libsmb2
    /// turns the server's NT status into one (`nterror_to_errno`). Only answers that can come
    /// from the server itself count as a refusal; anything else stays "couldn't reach".
    static func connecting(to server: String, share: String?, failure: any Error) -> NASError {
        let underlying = failure.localizedDescription
        guard let code = (failure as? POSIXError)?.code else {
            return failure as? NASError ?? .unreachable(server: server, underlying: underlying)
        }
        switch code {
        // ACCESS_DENIED, NETWORK_ACCESS_DENIED, ACCOUNT_DISABLED, PASSWORD_EXPIRED, …: a guest
        // session that may not sign, a share the user may not open.
        case .EACCES:
            return .refused(server: server, share: share, underlying: underlying)
        // libsmb2's LOGON_FAILURE. A socket refused by the host says so in its message ("Connection
        // refused"), and that one is a reachability problem.
        case .ECONNREFUSED where !underlying.localizedCaseInsensitiveContains("connection refused"):
            return .refused(server: server, share: share, underlying: underlying)
        // BAD_NETWORK_NAME: nothing by that name to connect to. Listing shares asks for IPC$, which
        // every server has, so there it can't mean a typo.
        case .ENOENT:
            if let share { return .noSuchShare(server: server, share: share, underlying: underlying) }
            return .refused(server: server, share: nil, underlying: underlying)
        default:
            return .unreachable(server: server, underlying: underlying)
        }
    }
}

/// A share a server offers, as its share list names it.
public struct NASShare: Hashable, Sendable {
    public var name: String
    /// The server's remark for it; often empty.
    public var comment: String

    public init(name: String, comment: String) {
        self.name = name
        self.comment = comment
    }

    /// The shares worth offering, in Finder order: administrative and hidden ones (`IPC$`, `C$`,
    /// `print$`) are left out, and a name the server lists twice shows once.
    static func browsable(_ listed: [(name: String, comment: String)]) -> [NASShare] {
        var seen = Set<String>()
        return listed
            .filter { !$0.name.isEmpty && !$0.name.hasSuffix("$") && seen.insert($0.name.lowercased()).inserted }
            .map { NASShare(name: $0.name, comment: $0.comment.trimmingCharacters(in: .whitespaces)) }
            .sorted { $0.name.naturallyPrecedes($1.name) }
    }
}

extension NASEntry {
    /// Where `name`, listed in `folder`, is relative to the library root.
    static func path(of name: String, in folder: String) -> String {
        folder.isEmpty ? name : folder + "/" + name
    }

    /// Folders no library lives in: the volume's and the NAS's own bookkeeping.
    static let systemFolderNames: Set<String> = [
        "system volume information", "recycler", "lost+found", // Windows, Linux volumes
        "#recycle", "#snapshot", "@eadir", "@tmp", "@sharebin", // Synology
        "@recycle", "@recently-snapshot", // QNAP
    ]

    /// The folders of a listing worth offering when choosing one, in Finder order: hidden
    /// (".TPDLNA", "$RECYCLE.BIN") and system folders are left out.
    static func browsableFolders(_ entries: [NASEntry]) -> [NASEntry] {
        entries
            .filter { entry in
                entry.isDirectory && !entry.name.hasPrefix(".") && !entry.name.hasPrefix("$")
                    && !systemFolderNames.contains(entry.name.lowercased())
            }
            .sorted { $0.name.naturallyPrecedes($1.name) }
    }
}

/// One SMB connection to one server. `SMB2Manager` serializes its own I/O on an internal
/// queue, so this wrapper only adds async ergonomics, reconnects, and path mapping. Both apps'
/// SMB goes through it — the bounded-read rule below was learned from a crash, and applies to
/// both.
public final class NASClient: @unchecked Sendable {
    public let server: NASServer
    private let manager: SMB2Manager
    private let connected = OSAllocatedUnfairLock(initialState: false)

    public init(server: NASServer, password: String) throws {
        self.server = server
        self.manager = try Self.makeManager(for: server, password: password)
    }

    private static func makeManager(for server: NASServer, password: String) throws -> SMB2Manager {
        var components = URLComponents()
        components.scheme = "smb"
        components.host = server.host
        if server.port != 445 { components.port = server.port }
        let credential = URLCredential(user: server.username, password: password, persistence: .forSession)
        guard let url = components.url, let manager = SMB2Manager(url: url, domain: server.domain, credential: credential) else {
            throw NASError.invalidServer
        }
        manager.timeout = 15
        return manager
    }

    public var isConnected: Bool { connected.withLock { $0 } }

    public func connect() async throws {
        let sw = Stopwatch()
        do {
            try await manager.connectShare(name: server.share, encrypted: false)
            connected.withLock { $0 = true }
            Logger.nas.info("[nas] connected \(self.server.name, privacy: .public) share=\(self.server.share, privacy: .public) in \(sw.ms, format: .fixed(precision: 0))ms")
        } catch {
            connected.withLock { $0 = false }
            let failure = NASError.connecting(to: server.name, share: server.share, failure: error)
            Logger.nas.error("[nas] connect failed host=\(self.server.host, privacy: .public) share=\(self.server.share, privacy: .public) code=\((error as NSError).code): \(error.localizedDescription, privacy: .public) → \(failure.kind, privacy: .public)")
            throw failure
        }
    }

    public func ensureConnected() async throws {
        if isConnected {
            do {
                try await manager.echo()
                return
            } catch {
                Logger.nas.notice("[nas] echo failed for \(self.server.name, privacy: .public) — reconnecting")
            }
        }
        try await connect()
    }

    public func disconnect() async {
        try? await manager.disconnectShare(gracefully: true)
        connected.withLock { $0 = false }
    }

    // MARK: - Directory listing

    public func list(_ relativePath: String) async throws -> [NASEntry] {
        try await ensureConnected()
        let sw = Stopwatch()
        let raw = try await manager.contentsOfDirectory(atPath: server.remotePath(for: relativePath), recursive: false)
        let entries = raw.compactMap { entry -> NASEntry? in
            guard let name = entry[.nameKey] as? String, !name.isEmpty, name != ".", name != ".." else { return nil }
            let isDirectory = (entry[.fileResourceTypeKey] as? URLFileResourceType) == .directory
            let size = (entry[.fileSizeKey] as? NSNumber)?.int64Value ?? (entry[.fileSizeKey] as? Int64) ?? 0
            let modified = entry[.contentModificationDateKey] as? Date
            let path = NASEntry.path(of: name, in: relativePath)
            return NASEntry(name: name, relativePath: path, isDirectory: isDirectory, size: size, modifiedAt: modified)
        }
        Logger.nas.debug("[nas] list \(relativePath.isEmpty ? "/" : relativePath, privacy: .public) → \(entries.count) entries in \(sw.ms, format: .fixed(precision: 0))ms")
        return entries
    }

    /// The folders in `relativePath`, for choosing one: no files, no hidden or system folders,
    /// in Finder order.
    public func folders(in relativePath: String) async throws -> [NASEntry] {
        NASEntry.browsableFolders(try await list(relativePath))
    }

    // MARK: - Shares

    /// The shares `server`'s host offers, administrative and hidden ones left out. `server.share`
    /// isn't used and may be empty: AMSMB2 asks over the host's IPC$ share, on a connection of
    /// its own that it closes when done — so this never disturbs a `NASClient`'s connection.
    public static func shares(on server: NASServer, password: String) async throws -> [NASShare] {
        let manager = try makeManager(for: server, password: password)
        let sw = Stopwatch()
        do {
            let listed = try await manager.listShares(enumerateHidden: false)
            let shares = NASShare.browsable(listed)
            Logger.nas.info("[nas] shares on \(server.host, privacy: .public): \(shares.count) of \(listed.count) listed in \(sw.ms, format: .fixed(precision: 0))ms")
            return shares
        } catch {
            let failure = NASError.connecting(to: server.name, share: nil, failure: error)
            Logger.nas.error("[nas] listing shares failed host=\(server.host, privacy: .public) code=\((error as NSError).code): \(error.localizedDescription, privacy: .public) → \(failure.kind, privacy: .public)")
            throw failure
        }
    }

    // MARK: - Reading

    /// Read chunk size. Each chunk is a bounded SMB read that runs to completion; we only ever
    /// stop *between* chunks. Aborting a libsmb2 read mid-stream (returning false from AMSMB2's
    /// streaming callbacks) crashed on device with a use-after-free in `read_cb`.
    public static let chunkSize: Int64 = 1_048_576

    /// Delivers `length` bytes from `offset` in bounded chunks; `onChunk` returns false to stop
    /// after the current chunk.
    public func read(_ relativePath: String, offset: Int64, length: Int64, onChunk: @escaping @Sendable (Data) -> Bool) async throws {
        try await ensureConnected()
        let remote = server.remotePath(for: relativePath)
        var position = offset
        let end = offset + length
        while position < end {
            let chunkEnd = min(end, position + Self.chunkSize)
            let wanted = chunkEnd - position
            let data = try await manager.contents(atPath: remote, range: position..<chunkEnd, progress: nil)
            if data.isEmpty { break }
            position += Int64(data.count)
            if !onChunk(data) { break }
            if Int64(data.count) < wanted { break } // short read = EOF
        }
    }

    /// Whole small files (a page image, a cover, a tag header). Never reads past `maxBytes`.
    public func readAll(_ relativePath: String, maxBytes: Int64 = 25_000_000) async throws -> Data {
        try await ensureConnected()
        let remote = server.remotePath(for: relativePath)
        return try await manager.contents(atPath: remote, range: Int64(0)..<maxBytes, progress: nil)
    }

    // MARK: - Downloading

    /// Copies a remote file to a local URL in bounded chunks, reporting (bytes, total); return
    /// false from `progress` to cancel between chunks.
    public func download(_ relativePath: String, to localURL: URL, progress: @escaping @Sendable (Int64, Int64) -> Bool) async throws {
        try await ensureConnected()
        try FileManager.default.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let total = try await fileSize(relativePath)
        let sw = Stopwatch()
        // Resume a partial file from a previous attempt instead of starting over.
        var position: Int64 = 0
        if let existing = try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(existing) < total {
            position = Int64(existing)
            Logger.nas.info("[nas] resuming \(relativePath, privacy: .public) at \(position) of \(total)")
        } else {
            FileManager.default.createFile(atPath: localURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: localURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(position))
        let remote = server.remotePath(for: relativePath)
        while position < total {
            let chunkEnd = min(total, position + Self.chunkSize * 4)
            let data = try await manager.contents(atPath: remote, range: position..<chunkEnd, progress: nil)
            if data.isEmpty { break }
            try handle.write(contentsOf: data)
            position += Int64(data.count)
            if !progress(position, total) {
                throw CancellationError()
            }
        }
        Logger.nas.info("[nas] downloaded \(relativePath, privacy: .public) \(position) bytes in \(sw.seconds, format: .fixed(precision: 1))s")
    }

    // MARK: - Uploading

    /// Uploads a local file to `relativePath` on the share, creating parent folders first and
    /// clearing any partial remote file so the write starts clean. Reports (bytes, total); return
    /// false from `progress` to stop (AMSMB2 aborts the transfer).
    public func upload(_ localURL: URL, to relativePath: String, progress: @escaping @Sendable (Int64, Int64) -> Bool) async throws {
        try await ensureConnected()
        let remote = server.remotePath(for: relativePath)
        try await ensureDirectory((remote as NSString).deletingLastPathComponent)
        let total = Int64((try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        try? await manager.removeItem(atPath: remote)
        let sw = Stopwatch()
        try await manager.uploadItem(at: localURL, toPath: remote) { written in progress(written, total) }
        Logger.nas.info("[nas] uploaded \(relativePath, privacy: .public) \(total) bytes in \(sw.seconds, format: .fixed(precision: 1))s")
    }

    /// Size of a remote file, or nil when it isn't there (used to skip files already mirrored).
    public func remoteSizeIfExists(_ relativePath: String) async -> Int64? {
        guard let size = try? await fileSize(relativePath), size > 0 else { return nil }
        return size
    }

    /// Creates each level of a directory path, ignoring "already exists".
    private func ensureDirectory(_ dir: String) async throws {
        guard !dir.isEmpty else { return }
        var path = ""
        for comp in dir.split(separator: "/").map(String.init) {
            path = path.isEmpty ? comp : path + "/" + comp
            try? await manager.createDirectory(atPath: path)
        }
    }

    public func fileSize(_ relativePath: String) async throws -> Int64 {
        try await ensureConnected()
        let attrs = try await manager.attributesOfItem(atPath: server.remotePath(for: relativePath))
        return (attrs[.fileSizeKey] as? NSNumber)?.int64Value ?? (attrs[.fileSizeKey] as? Int64) ?? 0
    }
}
