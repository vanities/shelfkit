import Foundation
import os

/// Browsing a server's shares and folders while adding it, so nobody has to type a share name
/// or a path. Shares are listed on a short-lived connection of AMSMB2's own; folders come
/// through one `NASClient` for the share being looked at, replaced when another share is
/// opened (small NASes and routers allow few connections) and closed when browsing ends.
@MainActor
final class NASBrowseSession {
    /// Host, port and login; its share and folder aren't used.
    let server: NASServer
    private let password: String
    private var client: NASClient?

    init(server: NASServer, password: String) {
        self.server = server
        self.password = password
    }

    func shares() async throws -> [NASShare] {
        try await NASClient.shares(on: server, password: password)
    }

    /// The folders at `path` inside `share` (empty = the share's top).
    func folders(inShare share: String, at path: String) async throws -> [NASEntry] {
        try await client(for: share).folders(in: path)
    }

    /// Where `path` inside `share` is, as the form would add it.
    func location(share: String, path: String) -> String {
        var place = server
        place.share = share
        place.path = path
        return place.displayLocation
    }

    func close() {
        Logger.nas.debug("[nas] browsing \(self.server.host, privacy: .public) ended")
        release()
    }

    /// Disconnects once whatever is still queued on the connection has finished.
    private func release() {
        guard let client else { return }
        self.client = nil
        Task { await client.disconnect() }
    }

    private func client(for share: String) throws -> NASClient {
        if let client, client.server.share == share { return client }
        release()
        var place = server
        place.share = share
        place.path = ""
        let client = try NASClient(server: place, password: password)
        self.client = client
        return client
    }
}

/// A place in the browser's navigation stack.
enum NASBrowseStep: Hashable {
    case shares
    /// `path` is relative to the share's top; empty is the top itself.
    case folder(share: String, path: String)
}

#if os(iOS)
import SwiftUI

/// The server's shares. Opening one shows its folders.
struct NASSharesView: View {
    let session: NASBrowseSession

    var body: some View {
        NASLoadingList(load: { try await session.shares() }) { shares in
            if shares.isEmpty {
                ContentUnavailableView("No Shares", systemImage: "externaldrive",
                                       description: Text("\(session.server.host) doesn't offer any shares to this login."))
            } else {
                List(shares, id: \.name) { share in
                    NavigationLink(value: NASBrowseStep.folder(share: share.name, path: "")) {
                        Label {
                            VStack(alignment: .leading) {
                                Text(share.name)
                                if !share.comment.isEmpty, share.comment != share.name {
                                    Text(share.comment)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: "externaldrive.connected.to.line.below")
                        }
                    }
                    .accessibilityIdentifier("nas.browse.share.\(share.name)")
                }
            }
        }
        .navigationTitle("Shares")
        .navigationSubtitle(session.server.host)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The folders in one folder of a share, and the button that picks it.
struct NASFoldersView: View {
    let session: NASBrowseSession
    let share: String
    let path: String
    let choose: (_ share: String, _ path: String) -> Void
    @State private var answered = false

    private var title: String {
        path.split(separator: "/").last.map(String.init) ?? share
    }

    var body: some View {
        NASLoadingList(load: { try await session.folders(inShare: share, at: path) }, loaded: $answered) { folders in
            if folders.isEmpty {
                ContentUnavailableView("No Folders", systemImage: "folder",
                                       description: Text(path.isEmpty ? "This share has no folders in it." : "This folder has no folders in it."))
            } else {
                List(folders, id: \.relativePath) { folder in
                    NavigationLink(value: NASBrowseStep.folder(share: share, path: folder.relativePath)) {
                        Label(folder.name, systemImage: "folder")
                    }
                    .accessibilityIdentifier("nas.browse.folder.\(folder.name)")
                }
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(session.location(share: share, path: path))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                // At the top of a share the library is the whole share: the Folder field stays empty.
                Button(path.isEmpty ? "Use This Share" : "Use This Folder") { choose(share, path) }
                    .buttonStyle(.glassProminent)
                    .disabled(!answered)
                    .accessibilityIdentifier("nas.browse.use")
            }
        }
    }
}

/// Loads when it first appears, then shows what came back — or the error, with a way to try
/// again. Coming back to it from a folder further in shows the same list without asking the
/// server again (a pushed screen ends the task underneath it, and its return starts it anew).
/// `loaded` says whether the last attempt answered.
struct NASLoadingList<Value: Sendable, Content: View>: View {
    let load: @MainActor () async throws -> Value
    var loaded: Binding<Bool>?
    @ViewBuilder let content: (Value) -> Content

    init(load: @escaping @MainActor () async throws -> Value, loaded: Binding<Bool>? = nil,
         @ViewBuilder content: @escaping (Value) -> Content) {
        self.load = load
        self.loaded = loaded
        self.content = content
    }

    private enum Phase {
        case loading
        case loaded(Value)
        case failed(String)
    }

    @State private var phase = Phase.loading
    @State private var attempt = 0
    /// The attempt whose answer `phase` shows; nil until one has answered.
    @State private var answered: Int?

    var body: some View {
        Group {
            switch phase {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let value):
                content(value)
            case .failed(let message):
                ContentUnavailableView {
                    Label("Couldn't Connect", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again") { attempt += 1 }
                        .accessibilityIdentifier("nas.browse.retry")
                }
            }
        }
        .task(id: attempt) {
            guard answered != attempt else { return }
            phase = .loading
            loaded?.wrappedValue = false
            do {
                let value = try await load()
                guard !Task.isCancelled else { return }
                phase = .loaded(value)
                answered = attempt
                loaded?.wrappedValue = true
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(error.localizedDescription)
                answered = attempt
            }
        }
    }
}
#endif
