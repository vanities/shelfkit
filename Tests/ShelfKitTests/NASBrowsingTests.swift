import XCTest
@testable import ShelfKit

/// Choosing a share and folder instead of typing them, and saying why a server didn't let us in.
final class NASBrowsingTests: XCTestCase {
    // MARK: - Why a connection failed

    private func failure(_ code: POSIXErrorCode, _ message: String? = nil) -> POSIXError {
        POSIXError(code, userInfo: message.map { [NSLocalizedDescriptionKey: $0] } ?? [:])
    }

    /// A guest session that may not sign its tree connect (the router's share before AMSMB2 4.0.5),
    /// or a login the share won't take: the server answered, so it isn't a network problem.
    func testAccessDeniedIsARefusalNotANetworkProblem() {
        let error = NASError.connecting(to: "10.0.0.1", share: "g", failure: failure(.EACCES,
            "Error code 13: Tree Connect failed with (0xc0000022) STATUS_ACCESS_DENIED."))
        guard case .refused(let server, let share, let underlying) = error else { return XCTFail("\(error)") }
        XCTAssertEqual(server, "10.0.0.1")
        XCTAssertEqual(share, "g")
        XCTAssertEqual(underlying, "Error code 13: Tree Connect failed with (0xc0000022) STATUS_ACCESS_DENIED.")
        XCTAssertEqual(error.localizedDescription,
                       "10.0.0.1 refused the login or access to the share \"g\". Check the username, password and share name. "
                       + "(Error code 13: Tree Connect failed with (0xc0000022) STATUS_ACCESS_DENIED.)")
        XCTAssertFalse(error.localizedDescription.contains("Couldn't reach"))
    }

    /// libsmb2 turns STATUS_LOGON_FAILURE into ECONNREFUSED; a socket the host refused says so.
    func testConnectionRefusedIsALoginFailureUnlessTheSocketWasRefused() {
        let logon = NASError.connecting(to: "nas", share: "media", failure: failure(.ECONNREFUSED,
            "Error code 61: Session setup failed with (0xc000006d) STATUS_LOGON_FAILURE"))
        guard case .refused = logon else { return XCTFail("\(logon)") }

        let socket = NASError.connecting(to: "nas", share: "media", failure: failure(.ECONNREFUSED,
            "Error code 61: smb2_service: socket error Connection refused(61) while connecting."))
        guard case .unreachable = socket else { return XCTFail("\(socket)") }

        let bare = NASError.connecting(to: "nas", share: "media", failure: failure(.ECONNREFUSED))
        guard case .unreachable = bare else { return XCTFail("\(bare)") }
    }

    /// STATUS_BAD_NETWORK_NAME: a share name that isn't there.
    func testAMissingShareIsNamed() {
        let error = NASError.connecting(to: "nas", share: "medai", failure: failure(.ENOENT, "Error code 2: Tree Connect failed"))
        guard case .noSuchShare(_, let share, _) = error else { return XCTFail("\(error)") }
        XCTAssertEqual(share, "medai")
        XCTAssertEqual(error.localizedDescription, "nas has no share named \"medai\". Check the share name. (Error code 2: Tree Connect failed)")
    }

    /// Listing shares names no share, so a refusal there is about the login alone.
    func testListingSharesBlamesOnlyTheLogin() {
        let denied = NASError.connecting(to: "nas", share: nil, failure: failure(.EACCES, "denied"))
        XCTAssertEqual(denied.localizedDescription, "nas refused the login. Check the username and password. (denied)")
        let missing = NASError.connecting(to: "nas", share: nil, failure: failure(.ENOENT, "gone"))
        guard case .refused(_, nil, _) = missing else { return XCTFail("\(missing)") }
    }

    /// Timeouts, unroutable hosts, names that don't resolve and anything unrecognised keep the
    /// network wording, with what AMSMB2 said in parentheses.
    func testEverythingElseIsStillUnreachable() {
        for code in [POSIXErrorCode.ETIMEDOUT, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .EIO, .ENETRESET, .EPERM] {
            let error = NASError.connecting(to: "nas", share: "media", failure: failure(code, "said \(code.rawValue)"))
            guard case .unreachable(let server, let underlying) = error else { return XCTFail("\(code): \(error)") }
            XCTAssertEqual(server, "nas")
            XCTAssertEqual(underlying, "said \(code.rawValue)")
            XCTAssertEqual(error.localizedDescription,
                           "Couldn't reach nas. Make sure this device is on the same network (or VPN) as your NAS. (said \(code.rawValue))")
        }
        let other = NASError.connecting(to: "nas", share: "media", failure: CocoaError(.fileReadUnknown))
        guard case .unreachable = other else { return XCTFail("\(other)") }
    }

    func testOurOwnErrorsPassThrough() {
        guard case .invalidServer = NASError.connecting(to: "nas", share: "media", failure: NASError.invalidServer) else {
            return XCTFail("invalidServer should pass through")
        }
    }

    // MARK: - Shares

    /// What the TP-Link router answers, and what a Windows or Samba server adds to it.
    func testOnlyBrowsableSharesAreOfferedInFinderOrder() {
        let listed: [(name: String, comment: String)] = [
            ("IPC$", "IPC Service"), ("Disk 10", ""), ("print$", "Printer Drivers"), ("C$", "Default share"),
            ("Disk 2", " USB disk "), ("", "nameless"), ("disk 2", "same share, other case"), ("G", ""),
        ]
        let shares = NASShare.browsable(listed)
        XCTAssertEqual(shares.map(\.name), ["Disk 2", "Disk 10", "G"])
        XCTAssertEqual(shares.first?.comment, "USB disk")
        XCTAssertEqual(NASShare.browsable([("G", "")]), [NASShare(name: "G", comment: "")])
        XCTAssertTrue(NASShare.browsable([("IPC$", "")]).isEmpty)
    }

    // MARK: - Folders

    private func entry(_ name: String, in folder: String = "", directory: Bool = true) -> NASEntry {
        NASEntry(name: name, relativePath: NASEntry.path(of: name, in: folder), isDirectory: directory, size: 0, modifiedAt: nil)
    }

    /// The router's own share root: dot files, the TP-Link DLNA folder, Windows' bookkeeping.
    func testOnlyFoldersWorthChoosingAreOfferedInFinderOrder() {
        let listing = [
            entry(".__admin_var.txt", directory: false), entry(".TPDLNA"), entry("$RECYCLE.BIN"), entry("Manga"),
            entry("System Volume Information"), entry("Volume 10"), entry("Messe.txt", directory: false), entry("Volume 2"),
            entry("@eaDir"), entry("#recycle"), entry("@Recycle"), entry("lost+found"), entry("Persönliche Dateien"),
        ]
        XCTAssertEqual(NASEntry.browsableFolders(listing).map(\.name), ["Manga", "Persönliche Dateien", "Volume 2", "Volume 10"])
    }

    func testChosenFoldersKeepTheirPathFromTheShareTop() {
        XCTAssertEqual(NASEntry.path(of: "Manga", in: ""), "Manga")
        XCTAssertEqual(NASEntry.path(of: "Berserk", in: "Manga"), "Manga/Berserk")
        XCTAssertEqual(NASEntry.path(of: "v01", in: "Manga/Berserk"), "Manga/Berserk/v01")
        let folders = NASEntry.browsableFolders([entry("Berserk", in: "Manga")])
        XCTAssertEqual(folders.map(\.relativePath), ["Manga/Berserk"])
    }

    // MARK: - Browsing session

    @MainActor
    func testTheBrowserSaysWhereAChoiceIs() {
        let server = NASServer(id: UUID(), name: "Router", host: "10.0.0.1", share: "", path: "", username: "", addedAt: .now)
        let session = NASBrowseSession(server: server, password: "")
        XCTAssertEqual(session.location(share: "G", path: ""), "smb://10.0.0.1/G")
        XCTAssertEqual(session.location(share: "G", path: "Manga/Berserk"), "smb://10.0.0.1/G/Manga/Berserk")
        var forwarded = server
        forwarded.port = 1445
        XCTAssertEqual(NASBrowseSession(server: forwarded, password: "").location(share: "media", path: "books"),
                       "smb://10.0.0.1:1445/media/books")
    }
}
