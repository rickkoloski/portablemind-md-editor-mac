import AppKit
import Foundation

/// Watches a single open file for external changes and delivers the
/// file's current text to `onChange` on the main queue.
///
/// Two signals feed one debounced read (i07 / i08, 2026-12-10):
///
/// 1. **Kernel vnode events** on the file (`DispatchSource`
///    `makeFileSystemObjectSource`, `O_EVTONLY`): write / extend /
///    attrib / rename / delete. Fast (~ms) and independent of whether
///    the writer used `NSFileCoordinator`.
/// 2. **NSFilePresenter** (`presentedItemDidChange`): kept as a second
///    signal. It was measured on 2026-12-10 to deliver every write
///    method too, but 0.5–1.1 s late.
///
/// An atomic replace (temp + rename over the path: Claude Code's
/// Edit / Write, `sed -i`, vim, md-editor's own D14 save) leaves the
/// vnode source watching the OLD inode, so on `.rename` / `.delete`
/// the source is torn down and re-attached to whatever is at the path
/// once it exists again. Only a path that stays missing past
/// `reattachTimeout` is reported as a deletion (`onDeleted`).
///
/// Reads are debounced (`debounceInterval` after the last event) so a
/// burst of writes produces one read of the final bytes, and a read
/// that returns the same text as the previous delivery is dropped.
/// The caller (EditorDocument) decides what to do with the text:
/// its own-save guard and its unsaved-edits guard live there.
final class ExternalEditWatcher: NSObject, NSFilePresenter {

    // MARK: - Tuning

    /// Quiet period after the last event before the file is read.
    var debounceInterval: TimeInterval = 0.12
    /// How long a missing path is retried before it counts as deleted.
    var reattachTimeout: TimeInterval = 1.0
    private let reattachPollInterval: TimeInterval = 0.05

    // MARK: - NSFilePresenter

    var presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue = .main

    // MARK: - Callbacks (main queue)

    var onChange: ((String) -> Void)?
    /// The path stayed missing after a delete / rename event.
    var onDeleted: (() -> Void)?

    // MARK: - State (main queue only)

    private var watchedURL: URL?
    private var vnodeSource: DispatchSourceFileSystemObject?
    private var pendingRead: DispatchWorkItem?
    private var reattachDeadline: Date?
    private var lastDeliveredText: String?
    /// Bumped on every watch()/stop() so stale async work is ignored.
    private var generation = 0

    // MARK: - Lifecycle

    /// Start watching `url`. Idempotent: re-watching tears down the
    /// previous registration first. The file's current text becomes the
    /// baseline, so the bytes already on disk are not delivered again.
    func watch(url: URL) {
        stop()
        generation += 1
        watchedURL = url
        lastDeliveredText = try? String(contentsOf: url, encoding: .utf8)
        presentedItemURL = url
        NSFileCoordinator.addFilePresenter(self)
        attachVnodeSource()
    }

    func stop() {
        generation += 1
        pendingRead?.cancel()
        pendingRead = nil
        reattachDeadline = nil
        detachVnodeSource()
        if presentedItemURL != nil {
            NSFileCoordinator.removeFilePresenter(self)
            presentedItemURL = nil
        }
        watchedURL = nil
    }

    deinit {
        pendingRead?.cancel()
        vnodeSource?.cancel()
        if presentedItemURL != nil {
            NSFileCoordinator.removeFilePresenter(self)
        }
    }

    // MARK: - Kernel vnode source

    private func attachVnodeSource() {
        guard let url = watchedURL, vnodeSource == nil else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke],
            queue: .main
        )
        let gen = generation
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src, gen == self.generation else { return }
            let flags = src.data
            if !flags.isDisjoint(with: [.rename, .delete, .revoke]) {
                // The inode we hold is no longer (or may no longer be)
                // the one at the path: an atomic replace or a delete.
                self.detachVnodeSource()
                self.beginReattach()
            } else {
                self.scheduleRead()
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        vnodeSource = src
    }

    private func detachVnodeSource() {
        vnodeSource?.cancel()
        vnodeSource = nil
    }

    /// After a rename / delete: poll for the path to exist again and
    /// re-attach (atomic replace), or report a deletion on timeout.
    private func beginReattach() {
        if reattachDeadline == nil {
            reattachDeadline = Date().addingTimeInterval(reattachTimeout)
        }
        attemptReattach(gen: generation)
    }

    private func attemptReattach(gen: Int) {
        guard gen == generation, let url = watchedURL, vnodeSource == nil else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            reattachDeadline = nil
            attachVnodeSource()
            scheduleRead()
            return
        }
        if let deadline = reattachDeadline, Date() >= deadline {
            reattachDeadline = nil
            onDeleted?()
            // Keep polling slowly: a file that comes back later (git
            // checkout, a lane re-creating it) resumes being watched.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.attemptReattach(gen: gen)
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + reattachPollInterval) { [weak self] in
            self?.attemptReattach(gen: gen)
        }
    }

    // MARK: - Debounced read

    private func scheduleRead() {
        pendingRead?.cancel()
        let gen = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation else { return }
            self.readAndDeliver()
        }
        pendingRead = item
        DispatchQueue.main.asyncAfter(deadline: .now() + debounceInterval, execute: item)
    }

    private func readAndDeliver() {
        guard let url = watchedURL else { return }
        var text: String?
        let coordinator = NSFileCoordinator(filePresenter: self)
        var readError: NSError?
        coordinator.coordinate(readingItemAt: url, options: [], error: &readError) { coordinatedURL in
            text = try? String(contentsOf: coordinatedURL, encoding: .utf8)
        }
        if let readError {
            NSLog("ExternalEditWatcher: coordinated read failed: \(readError)")
        }
        guard let text, text != lastDeliveredText else { return }
        lastDeliveredText = text
        onChange?(text)
    }

    // MARK: - NSFilePresenter callbacks (main queue)

    func presentedItemDidChange() {
        scheduleRead()
    }

    func presentedItemDidMove(to newURL: URL) {
        // A rename of the file itself (Finder, `mv a b`). Follow it.
        presentedItemURL = newURL
        watchedURL = newURL
        detachVnodeSource()
        attachVnodeSource()
    }

    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        // Do NOT tear the watcher down (i07): a replace can be reported
        // as a deletion. Treat it like a vnode delete: re-attach if the
        // path comes back, report a deletion only if it stays gone.
        detachVnodeSource()
        beginReattach()
        completionHandler(nil)
    }
}

/// What EditorDocument does with text the watcher delivered.
/// Pure so it is unit-testable without the app host.
enum ExternalChangeDecision: Equatable {
    /// Same bytes as the last save (our own save echoing back) or the
    /// buffer already holds this text: nothing to do.
    case ignore
    /// Clean buffer: replace it with the disk text.
    case reload
    /// The buffer has unsaved edits: keep them, flag the tab.
    case keepLocalEdits

    static func decide(diskText: String, source: String, lastSavedSource: String) -> ExternalChangeDecision {
        if diskText == lastSavedSource || diskText == source { return .ignore }
        if source != lastSavedSource { return .keepLocalEdits }
        return .reload
    }
}
