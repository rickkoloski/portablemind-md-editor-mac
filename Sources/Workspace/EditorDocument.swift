import AppKit
import Combine
import Foundation

/// Per-tab state. Each open file in the workspace is one
/// `EditorDocument`. Owns the source buffer, the associated
/// `DocumentType`, and the external-edit watcher that reflects disk
/// changes into the buffer.
///
/// Named with the `Editor` prefix to avoid collision with swift-
/// markdown's `Markdown.Document` type, which the renderer uses for
/// AST traversal.
@MainActor
final class EditorDocument: ObservableObject, Identifiable {
    let id = UUID()

    @Published var url: URL?
    @Published var source: String
    @Published var externallyDeleted: Bool = false
    /// D9: an external command (CLI / URL scheme / future MCP) can
    /// request that the editor place the caret at a specific target
    /// after the document is shown. The EditorContainer's coordinator
    /// consumes this and clears it back to `nil` on apply.
    @Published var pendingFocusTarget: EditorFocusTarget? = nil

    /// D18 phase 5 → D19 phase 3: read-only state.
    /// - Always false for `.local` origin.
    /// - For `.portableMind(...)`: starts as `!connector.canWrite(node)`
    ///   at open time. Save errors that imply permanent denial (write
    ///   forbidden) flip this to true.
    /// Reactive so EditorContainer can update `textView.isEditable`.
    @Published private(set) var isReadOnly: Bool

    /// D19 phase 3: in-flight save indicator. UI shows a small spinner
    /// next to the tab title. While true, ⌘S is a no-op (debounced —
    /// not queued). Optimistic: typing remains responsive.
    @Published private(set) var isSaving: Bool = false

    /// D19 phase 3: source-at-last-successful-save baseline. Drives the
    /// `dirty` predicate (source != lastSavedSource).
    @Published private(set) var lastSavedSource: String

    /// Where this document came from. `.local` for filesystem-backed
    /// tabs (the D6 path); `.portableMind(...)` for tabs opened via
    /// the connector.
    /// D23 — origin can change after Save As (PM→PM puts the same tab
    /// behind a different LlmFile). `private(set)` so only the document's
    /// own mutators (D14 `saveAs`, D23 `updateAfterSaveAs`) can write.
    @Published private(set) var origin: Origin

    enum Origin {
        case local
        case portableMind(connectorID: String, fileID: Int, displayPath: String)
    }

    /// D19 phase 3: the ConnectorNode the tab was opened from. Carries
    /// the connector reference, the file's `id` (for connector lookup)
    /// and `lastSeenUpdatedAt` (for phase 4's conflict detection).
    /// `nil` for `.local` origin (which uses the existing url path).
    /// Refreshed after every successful PM save so subsequent saves
    /// see the new server timestamp.
    private(set) var connectorNode: ConnectorNode?

    /// D30 — sessions interested in this tab's Submit events.
    /// v1 caps the active set at 1 (current dogfood reality). Array
    /// shape is forward-compat insurance for a possible n:m UX.
    @Published private(set) var interestedSessions: [SessionInterest] = []

    /// Replace the interest set with a single session (v1 1:1 cap).
    /// Re-registering with a different session replaces the prior one.
    func setInterestedSession(_ interest: SessionInterest) {
        interestedSessions = [interest]
    }

    /// Remove a specific session's interest, leaving any others (n:m
    /// future) untouched. Under v1's 1:1 cap, removing the lone
    /// session empties the set.
    func removeInterestedSession(sessionID: String) {
        interestedSessions.removeAll { $0.sessionID == sessionID }
    }

    /// Drop all interest. Called implicitly via deallocation when a
    /// tab is closed.
    func clearInterestedSessions() {
        interestedSessions = []
    }

    let documentType: any DocumentType

    private let watcher = ExternalEditWatcher()

    init(url: URL?,
         source: String,
         documentType: any DocumentType,
         isReadOnly: Bool = false,
         origin: Origin = .local,
         connectorNode: ConnectorNode? = nil) {
        self.url = url
        self.source = source
        self.lastSavedSource = source
        self.documentType = documentType
        self.isReadOnly = isReadOnly
        self.origin = origin
        self.connectorNode = connectorNode

        watcher.onChange = { [weak self] newText in
            guard let self else { return }
            Task { @MainActor in self.applyExternalText(newText) }
        }
        watcher.onDeleted = { [weak self] in
            guard let self else { return }
            Task { @MainActor in self.externallyDeleted = true }
        }
        // PM tabs have no local file to watch (read or write — saves
        // go through the connector, not the filesystem).
        let isPortableMind: Bool = {
            if case .portableMind = origin { return true }
            return false
        }()
        if !isPortableMind, let url { watcher.watch(url: url) }
    }

    deinit {
        watcher.stop()
    }

    /// i07 / i08 (2026-12-10): the file changed on disk while this tab
    /// had unsaved edits. The edits are kept (never silently replaced);
    /// the tab shows a marker. Cleared by the next save or by a later
    /// external change that arrives while the buffer is clean.
    @Published private(set) var externalChangeWhileDirty: Bool = false

    /// Reconcile text the watcher read from disk with the buffer.
    /// - Own save echoing back (`== lastSavedSource`, 2026-05-22 guard)
    ///   or text the buffer already holds: ignored, no re-render (a
    ///   re-render restores the caret by raw offset and can land it in
    ///   the wrong table cell).
    /// - Clean buffer: replaced with the disk text.
    /// - Unsaved edits: kept; `externalChangeWhileDirty` flags the tab.
    func applyExternalText(_ newText: String) {
        externallyDeleted = false
        switch ExternalChangeDecision.decide(diskText: newText,
                                             source: source,
                                             lastSavedSource: lastSavedSource) {
        case .ignore:
            return
        case .keepLocalEdits:
            externalChangeWhileDirty = true
        case .reload:
            externalChangeWhileDirty = false
            source = newText
            lastSavedSource = newText
        }
    }

    /// D19 phase 3: source has unsaved edits relative to the last
    /// successful save. Local saves update `lastSavedSource` after
    /// `writeAndRewatch`; PM saves update it after `connector.saveFile`.
    var dirty: Bool { source != lastSavedSource }

    /// The filename shown in the tab and the empty-state placeholder.
    /// PM tabs derive the name from the origin's display path since
    /// they have no `url`.
    var displayName: String {
        if let url { return url.lastPathComponent }
        switch origin {
        case .local:
            return "Untitled"
        case .portableMind(_, _, let displayPath):
            return (displayPath as NSString).lastPathComponent
        }
    }

    // MARK: - D14 / D19 Save / Save As

    enum SaveError: LocalizedError {
        case noURL
        case readOnly
        case writeFailed(URL, Error)
        case writeForbidden(String)
        case storageQuotaExceeded(String)
        case networkSaveFailed(Error)
        case unsupportedSaveAs

        var errorDescription: String? {
            switch self {
            case .noURL:
                return "Document has no file location yet — use Save As…"
            case .readOnly:
                return "This document is read-only."
            case .writeFailed(let url, let underlying):
                return "Couldn't save \(url.lastPathComponent): \(underlying.localizedDescription)"
            case .writeForbidden(let body):
                return "Write denied by PortableMind: \(body)"
            case .storageQuotaExceeded(let body):
                return "PortableMind storage quota exceeded: \(body)"
            case .networkSaveFailed(let underlying):
                return "Network error during save: \(underlying.localizedDescription)"
            case .unsupportedSaveAs:
                return "Save As is not yet supported for PortableMind documents. Use the PortableMind web UI to rename or move; the editor will pick up the change. (A future deliverable will add Save As + New File for PortableMind.)"
            }
        }
    }

    /// Save the current buffer. Routes by origin:
    /// - `.local` → atomic UTF-8 write through the watcher-stop guard
    ///   (D14 behavior, unchanged).
    /// - `.portableMind` → `connector.saveFile(node, bytes:, force:)`;
    ///   updates `connectorNode` (refreshed `lastSeenUpdatedAt`) and
    ///   `lastSavedSource` on success.
    ///
    /// `force == true` (D19 phase 4) skips the optimistic conflict
    /// check on PM tabs. Has no effect for Local.
    func save(force: Bool = false) async throws {
        if isReadOnly { throw SaveError.readOnly }
        if isSaving { return }   // debounce concurrent saves on the same tab

        switch origin {
        case .local:
            guard let url else { throw SaveError.noURL }
            try writeAndRewatch(url: url)
            lastSavedSource = source
            externalChangeWhileDirty = false

        case .portableMind:
            guard let node = connectorNode else {
                throw SaveError.readOnly   // shouldn't happen — PM tabs always have a node
            }
            isSaving = true
            defer { isSaving = false }
            do {
                let snapshot = source
                let bytes = Data(snapshot.utf8)
                let updatedNode = try await node.connector.saveFile(
                    node, bytes: bytes, force: force)
                connectorNode = updatedNode
                lastSavedSource = snapshot
            } catch let cerr as ConnectorError {
                switch cerr {
                case .writeForbidden(let body):
                    isReadOnly = true
                    throw SaveError.writeForbidden(body)
                case .storageQuotaExceeded(let body):
                    throw SaveError.storageQuotaExceeded(body)
                case .network(let underlying):
                    throw SaveError.networkSaveFailed(underlying)
                default:
                    throw cerr
                }
            }
        }
    }

    /// Save As. Local: writes to a new URL (D14). PortableMind: callers
    /// route through the D23 SaveAsSheet → PMFileOperations.saveAs path
    /// instead of this method (which still throws .unsupportedSaveAs to
    /// guard against any code path that didn't migrate). D23 phase 2:
    /// MdEditorApp.saveAsFocused branches on origin and invokes the
    /// sheet for PM tabs; this method only runs for Local.
    func saveAs(to newURL: URL) throws {
        if isReadOnly { throw SaveError.readOnly }
        if case .portableMind = origin {
            throw SaveError.unsupportedSaveAs
        }
        try writeAndRewatch(url: newURL)
        self.url = newURL
        self.lastSavedSource = source
    }

    /// D23 — replace the document's origin / connectorNode / url after a
    /// Save As mutation. The buffer (`source`) is preserved; clears
    /// `dirty` by setting `lastSavedSource` to the buffer at mutation
    /// time. Caller is responsible for ensuring the new node already
    /// exists on the server / disk (this method just rebinds the tab).
    @MainActor
    func updateAfterSaveAs(newOrigin: Origin,
                           newConnectorNode: ConnectorNode?,
                           newURL: URL?) {
        self.origin = newOrigin
        self.connectorNode = newConnectorNode
        self.url = newURL
        self.lastSavedSource = source
        self.isReadOnly = false   // a freshly-created file is writable
    }

    /// D23 phase 4 — replace the document's origin + connectorNode after
    /// a Rename or Move mutation. The file's identity (LlmFile.id /
    /// fileURL stem) is unchanged — only the displayed name / path /
    /// parent. Buffer + lastSavedSource untouched; rename/move don't
    /// change content. isReadOnly + url untouched.
    @MainActor
    func updateAfterRenameOrMove(newOrigin: Origin,
                                 newConnectorNode: ConnectorNode?) {
        self.origin = newOrigin
        self.connectorNode = newConnectorNode
    }

    private func writeAndRewatch(url: URL) throws {
        watcher.stop()
        do {
            try source.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            // Re-watch even on failure so external edits resume tracking.
            watcher.watch(url: url)
            throw SaveError.writeFailed(url, error)
        }
        // Set BEFORE restarting the watcher so the equality check in
        // watcher.onChange recognizes the next event (our own save's
        // file-system notification) and skips the re-render. Without
        // this ordering there's a race: the watcher could deliver
        // synchronously during re-watch and see the stale (pre-save)
        // lastSavedSource. 2026-05-22.
        lastSavedSource = source
        watcher.watch(url: url)
    }
}
