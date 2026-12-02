import XCTest
@testable import ShelfKit

/// Against a real SMB share, only when one is named in the environment — e.g. the Docker test
/// share both apps use:
///
///     SHELFKIT_SMB_HOST=127.0.0.1 SHELFKIT_SMB_PORT=1445 SHELFKIT_SMB_SHARE=manga \
///     SHELFKIT_SMB_USER=… SHELFKIT_SMB_PASSWORD=… swift test --filter NASClientIntegrationTests
///
/// Credentials never live in this repo.
final class NASClientIntegrationTests: XCTestCase {
    private func server() throws -> (server: NASServer, password: String) {
        let env = ProcessInfo.processInfo.environment
        guard let host = env["SHELFKIT_SMB_HOST"], let share = env["SHELFKIT_SMB_SHARE"] else {
            throw XCTSkip("No SMB share named in the environment")
        }
        let server = NASServer(id: UUID(), name: "Test", host: host, port: Int(env["SHELFKIT_SMB_PORT"] ?? "") ?? 445,
                               share: share, path: env["SHELFKIT_SMB_PATH"] ?? "", username: env["SHELFKIT_SMB_USER"] ?? "",
                               addedAt: .now)
        return (server, env["SHELFKIT_SMB_PASSWORD"] ?? "")
    }

    private func client() throws -> NASClient {
        let (server, password) = try server()
        return try NASClient(server: server, password: password)
    }

    /// The first file somewhere in the first few folders — the share's layout isn't assumed.
    private func someFile(_ client: NASClient) async throws -> NASEntry {
        var folders = [""]
        while let folder = folders.first, folders.count < 50 {
            folders.removeFirst()
            let entries = try await client.list(folder)
            if let file = entries.first(where: { !$0.isDirectory && $0.size > 0 }) { return file }
            folders += entries.filter(\.isDirectory).map(\.relativePath)
        }
        throw XCTSkip("No file found on the share")
    }

    func testListReadAndDownloadAgree() async throws {
        let client = try client()
        try await client.connect()
        let file = try await someFile(client)
        let size = try await client.fileSize(file.relativePath)
        XCTAssertEqual(size, file.size, "the listing and the file agree on its size")

        // A bounded read in chunks, as a stream reads: exactly the bytes asked for.
        let collected = Collected()
        let length = min(file.size, 3 * NASClient.chunkSize + 17)
        try await client.read(file.relativePath, offset: 0, length: length) { chunk in collected.append(chunk); return true }
        XCTAssertEqual(Int64(collected.data.count), length)

        // A download matches the file, byte for byte at the start.
        let local = FileManager.default.temporaryDirectory.appending(path: "NASClientIntegration-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: local) }
        try await client.download(file.relativePath, to: local) { _, _ in true }
        let downloaded = try Data(contentsOf: local)
        XCTAssertEqual(Int64(downloaded.count), file.size)
        XCTAssertEqual(downloaded.prefix(Int(length)), collected.data)
        await client.disconnect()
    }

    func testRelocationMatchesRealListingsAndRejectsMissingOrChangedFiles() async throws {
        let client = try client()
        try await client.connect()
        let file = try await someFile(client)
        let files = [RelinkFile(path: file.relativePath, bytes: file.size)]
        let matches = try await NASRelocation.missing(files: files) { try await client.list($0) }
        XCTAssertTrue(matches.isEmpty)
        let changed = RelinkFile(path: file.relativePath, bytes: file.size + 1)
        let absent = RelinkFile(path: "missing-\(UUID().uuidString).cbz", bytes: 1)
        let rejected = try await NASRelocation.missing(files: [changed, absent]) { try await client.list($0) }
        XCTAssertEqual(rejected, [changed.path, absent.path])
        await client.disconnect()
    }

    // The browser's calls, all read-only: listing shares and folders, and a share that isn't there.

    func testSharesIncludeTheConfiguredOneAndNoAdministrativeShares() async throws {
        let (server, password) = try server()
        let shares = try await NASClient.shares(on: server, password: password)
        XCTAssertTrue(shares.contains { $0.name.caseInsensitiveCompare(server.share) == .orderedSame }, "\(shares)")
        XCTAssertFalse(shares.contains { $0.name.hasSuffix("$") })
    }

    func testSharesDoNotDisturbAnOpenConnection() async throws {
        let (server, password) = try server()
        let client = try NASClient(server: server, password: password)
        try await client.connect()
        let before = try await client.list("")
        _ = try await NASClient.shares(on: server, password: password)
        let after = try await client.list("")
        XCTAssertEqual(Set(after.map(\.relativePath)), Set(before.map(\.relativePath)))
        await client.disconnect()
    }

    func testFoldersAreOnlyFoldersWorthChoosingInFinderOrder() async throws {
        let client = try client()
        let folders = try await client.folders(in: "")
        XCTAssertTrue(folders.allSatisfy(\.isDirectory))
        XCTAssertFalse(folders.contains { $0.name.hasPrefix(".") || $0.name.hasPrefix("$") })
        XCTAssertEqual(folders.map(\.name), folders.map(\.name).sorted { $0.naturallyPrecedes($1) })
        guard let first = folders.first else { return }
        let inside = try await client.folders(in: first.relativePath)
        XCTAssertTrue(inside.allSatisfy { $0.relativePath == first.relativePath + "/" + $0.name })
        await client.disconnect()
    }

    /// The server answers, so the message must not send anyone to check their Wi-Fi.
    func testAShareThatIsNotThereIsNotCalledUnreachable() async throws {
        var (server, password) = try server()
        server.share = "shelfkit-no-such-share-\(UUID().uuidString.prefix(8))"
        let client = try NASClient(server: server, password: password)
        do {
            try await client.connect()
            XCTFail("connected to a share that isn't there")
        } catch let error as NASError {
            if case .unreachable = error { XCTFail(error.localizedDescription) }
            XCTAssertFalse(error.localizedDescription.contains("Couldn't reach"), error.localizedDescription)
        }
    }
}

/// Chunks arrive on AMSMB2's queue; gathered under a lock.
private final class Collected: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = Data()
    func append(_ chunk: Data) { lock.withLock { storage.append(chunk) } }
    var data: Data { lock.withLock { storage } }
}
