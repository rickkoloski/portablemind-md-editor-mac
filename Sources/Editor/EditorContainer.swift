import AppKit
import Combine
import SwiftUI

/// SwiftUI → AppKit bridge hosting the live-render editor for a
/// single `EditorDocument`.
///
/// D6 refactor: takes an `EditorDocument` reference instead of a
/// fileURL binding. `WorkspaceView` gives each EditorContainer a
/// stable `.id(doc.id)` so SwiftUI rebuilds the container (and thus
/// the NSTextView) when the focused document changes. Keeps state
/// cleanly scoped per-document without having to manage cross-doc
/// swapping inside a single NSTextView.
///
/// **TextKit 1 host** as of D17. The explicit init chain on
/// `LiveRenderTextView` ensures `textLayoutManager` is never present;
/// the runtime assert in that init is the trip wire. See
/// `docs/current_work/specs/d17_textkit1_migration_spec.md` § 2.
struct EditorContainer: NSViewRepresentable {
    @ObservedObject var document: EditorDocument
    @ObservedObject var settings: AppSettings = .shared

    func makeCoordinator() -> Coordinator {
        Coordinator(document: document)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        let textView = LiveRenderTextView()
        textView.isEditable = !document.isReadOnly
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.font = Typography.baseFont
        textView.textContainerInset = NSSize(width: 24, height: 16)
        textView.autoresizingMask = [.width]
        textView.setAccessibilityIdentifier(AccessibilityIdentifiers.mainEditor)

        textView.delegate = context.coordinator
        context.coordinator.textView = textView
        context.coordinator.wireDocumentSubscription()

        // D17 phase 1: TK2-specific setup retired (table layout
        // delegate, cell-selection data source, double-click reveal,
        // cell-edit overlay/modal). Tables will render incorrectly
        // until phase 2 ports the markdown renderer to emit native
        // NSTextTable attributes; non-table content renders normally.
        // Tripwire: assertion in LiveRenderTextView.init() will fire
        // if the text view ends up on TK2 by accident.

        // Seed the text view from the document. The renderer reads
        // `document.source` directly and produces a fully-attributed
        // string that replaces storage; we don't pre-load `string`
        // here because that would seed the storage with raw markdown
        // (pipes etc.) which the renderer would then have to re-
        // initialize anyway.
        context.coordinator.renderCurrentText(in: textView)

        // Publish this text view as the active dispatch target so the
        // global toolbar / menu commands route here.
        EditorDispatcherRegistry.shared.register(for: textView)

        // TEST-HARNESS: register this text view with the debug harness
        // sink so the autonomous test driver can inspect / drive editor
        // state. Compiled out of release builds.
        #if DEBUG
        HarnessActiveSink.shared.register(textView)
        #endif

        scroll.documentView = textView
        syncLineNumberRuler(in: scroll, textView: textView,
                            coordinator: context.coordinator)

        // D15.1 — feed scroll position into the debug HUD probe.
        // Observe `boundsDidChange` on the contentView (clip view); set
        // contentView.postsBoundsChangedNotifications first.
        scroll.contentView.postsBoundsChangedNotifications = true
        // D24 fix-up 2026-05-06 — scroll's frame changes when SwiftUI
        // sizes the NSViewRepresentable; we observe this to trigger an
        // initial-layout reflow so tables don't freeze at the 800pt
        // fallback width on file open. Default is already true, set
        // explicitly to be defensive against any subclass override.
        scroll.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView,
            queue: .main
        ) { [weak scroll] _ in
            guard let scroll else { return }
            DebugProbe.shared.recordScroll(scroll.contentView.bounds.origin.y)
        }
        DebugProbe.shared.recordScroll(scroll.contentView.bounds.origin.y)

        // D31 phase 3 — attach scroll-line capture observer on the same
        // bounds notification, debounced 500ms, forwarded to WorkspaceStore.
        context.coordinator.attachScrollLineCapture(to: scroll)

        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        // Focused-document changes rebuild this view via the
        // `.id(doc.id)` modifier on WorkspaceView's detail. No
        // cross-document swap here. Within-document state changes
        // (text reloaded from disk, etc.) flow through the Combine
        // subscription wired in `wireDocumentSubscription()`.
        if let textView = nsView.documentView as? LiveRenderTextView {
            syncLineNumberRuler(in: nsView, textView: textView,
                                coordinator: context.coordinator)
        }
    }

    /// Attach or detach the line-number ruler based on current
    /// settings. Idempotent — called from both makeNSView and
    /// updateNSView.
    private func syncLineNumberRuler(in scroll: NSScrollView,
                                     textView: LiveRenderTextView,
                                     coordinator: Coordinator) {
        if settings.lineNumbersVisible {
            if coordinator.ruler == nil {
                scroll.hasVerticalRuler = true
                let ruler = LineNumberRulerView(textView: textView)
                scroll.verticalRulerView = ruler
                scroll.rulersVisible = true
                coordinator.ruler = ruler
            }
        } else {
            if coordinator.ruler != nil {
                scroll.rulersVisible = false
                scroll.verticalRulerView = nil
                scroll.hasVerticalRuler = false
                coordinator.ruler = nil
            }
        }
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var textView: LiveRenderTextView?
        var ruler: LineNumberRulerView?
        let cursorTracker = CursorLineTracker()
        private let document: EditorDocument
        private var cancellables: Set<AnyCancellable> = []

        /// D24 phase 5 / 2026-05-06 fix-up — debounced reflow on window
        /// resize and initial layout. Cancelled and rescheduled on each
        /// notification; fires renderCurrentText 50ms after the storm
        /// subsides.
        private var resizeReflowTask: Task<Void, Never>?

        init(document: EditorDocument) {
            self.document = document
        }

        deinit {
            // Notification observers added via the closure-based API
            // return opaque tokens; we keep them on the coordinator so
            // they live exactly as long as the coordinator does.
            if let token = resizeObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = scrollFrameObserver {
                NotificationCenter.default.removeObserver(token)
            }
            if let token = scrollLineObserver {
                NotificationCenter.default.removeObserver(token)
            }
            resizeReflowTask?.cancel()
            scrollLineDebounceTask?.cancel()
        }

        /// Opaque tokens from `NotificationCenter.addObserver(forName:...)`.
        /// Must be held to keep the observer alive and removed on deinit.
        private var resizeObserver: NSObjectProtocol?
        private var scrollFrameObserver: NSObjectProtocol?
        /// D31 phase 3 — scroll bounds observer for first-visible-line
        /// capture. Separate from the existing DebugProbe observer so
        /// each can be removed independently.
        private var scrollLineObserver: NSObjectProtocol?
        /// D31 phase 3 — 500ms trailing debounce on scroll-line capture.
        /// Cancelled + rescheduled on each bounds change.
        private var scrollLineDebounceTask: Task<Void, Never>?

        func wireDocumentSubscription() {
            // When the document's source changes externally (e.g., an
            // agent writes to the file), reflect it into the text view
            // while preserving caret position on unchanged prefix.
            document.$source
                .dropFirst()
                .sink { [weak self] newText in
                    guard let self, let textView = self.textView else { return }
                    // D17: when the source changes BECAUSE we just
                    // serialized a user edit (textDidChange path),
                    // skip the re-render — storage is already correct.
                    // Re-rendering would replace storage and reset
                    // the caret.
                    if self.isApplyingUserEditToSource { return }
                    // i07 / i08 (2026-12-10): `@Published` emits in
                    // willSet, so `document.source` still holds the OLD
                    // text here. Render the delivered value; reading
                    // the property left the front tab one write behind
                    // (and switching tabs "fixed" it by rebuilding the
                    // view from the by-then-updated property).
                    self.renderCurrentText(in: textView, source: newText)
                }
                .store(in: &cancellables)

            // D19 phase 3 — react to runtime read-only flips. PM tabs
            // start with `isReadOnly` driven by `connector.canWrite`;
            // a `writeForbidden` response on save flips it to true.
            document.$isReadOnly
                .removeDuplicates()
                .sink { [weak self] readOnly in
                    self?.textView?.isEditable = !readOnly
                }
                .store(in: &cancellables)

            // D9: apply pending caret focus requests (from CLI or URL
            // scheme) after the text view is seeded and laid out. We
            // don't dropFirst — @Published replays the current value on
            // subscribe, so a target set before Container creation is
            // honored. The async hop pushes the apply past initial
            // layout on fresh opens so scrollRangeToVisible has real
            // geometry to work against.
            document.$pendingFocusTarget
                .sink { [weak self] target in
                    guard let self, let target else { return }
                    self.scheduleApply(target)
                }
                .store(in: &cancellables)

            subscribeToReflowTriggers()
        }

        /// D24 phase 5 — debounced reflow trigger.
        ///
        /// Two notifications feed the same `scheduleResizeReflow` debounce:
        ///
        /// 1. `NSWindow.didResizeNotification` — fires continuously during a
        ///    user drag-resize. The cancel-and-reschedule keeps the reflow
        ///    waiting until the drag eases (50ms tail; Q3 originally
        ///    specified 100ms, shortened 2026-05-06 alongside the
        ///    initial-layout fix to keep file-open snappy).
        /// 2. `NSView.frameDidChangeNotification` on the scroll view — fires
        ///    when SwiftUI/AppKit sizes the NSViewRepresentable after
        ///    `makeNSView` returns. Without this, the very first
        ///    `renderCurrentText` runs against an unsized text container and
        ///    falls back to the 800pt default; the table then "freezes" at
        ///    the wrong viewport until the user drag-resizes (the original
        ///    D24 ship-day defect, fixed 2026-05-06).
        ///
        /// Both observers are object-less (filtered inside the handler) so
        /// they survive AppKit re-parenting the textView between windows
        /// during attach.
        private func subscribeToReflowTriggers() {
            resizeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResizeNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self,
                      let tv = self.textView,
                      let resized = note.object as? NSWindow,
                      resized === tv.window else { return }
                self.scheduleResizeReflow(in: tv)
            }

            scrollFrameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let self,
                      let tv = self.textView,
                      let scroll = tv.enclosingScrollView,
                      let resized = note.object as? NSView,
                      resized === scroll else { return }
                self.scheduleResizeReflow(in: tv)
            }
        }

        private func scheduleResizeReflow(in textView: LiveRenderTextView) {
            resizeReflowTask?.cancel()
            resizeReflowTask = Task { @MainActor [weak self] in
                // 50ms tail. NSWindow.didResizeNotification fires many
                // times during a drag (every frame, ~16ms); the cancel-
                // and-reschedule keeps the reflow waiting until the storm
                // subsides. 50ms is short enough that the initial-layout
                // reflow on file open is barely-perceptible while still
                // coalescing drag bursts. Q3 originally specified 100ms
                // for drag-only; the 2026-05-06 fix-up added the same
                // path for initial-layout reflow and shortened the tail
                // to keep file-open snappy.
                try? await Task.sleep(nanoseconds: 50_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                self.renderCurrentText(in: textView)
            }
        }

        /// D31 phase 3 — attach the scroll-line capture observer. Held
        /// on the coordinator (token in `scrollLineObserver`) so it
        /// lives exactly as long as the document does.
        func attachScrollLineCapture(to scroll: NSScrollView) {
            scrollLineObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scroll.contentView,
                queue: .main
            ) { [weak self, weak scroll] _ in
                guard let self, let scroll else { return }
                self.scheduleScrollLineCapture(in: scroll)
            }
        }

        /// D31 phase 3 — debounced 500ms trailing capture. Reads the
        /// first visible character index from the public NSTextView API
        /// (`characterIndexForInsertion(at:)`) — does not touch the
        /// layout manager.
        private func scheduleScrollLineCapture(in scroll: NSScrollView) {
            scrollLineDebounceTask?.cancel()
            scrollLineDebounceTask = Task { @MainActor [weak self, weak scroll] in
                try? await Task.sleep(nanoseconds: 500_000_000)
                if Task.isCancelled { return }
                guard let self, let scroll,
                      let textView = scroll.documentView as? NSTextView else { return }
                let topY = scroll.contentView.documentVisibleRect.origin.y
                let topPoint = NSPoint(x: 0, y: topY)
                let charIndex = textView.characterIndexForInsertion(at: topPoint)
                let line = textView.string.lineNumber(forCharacterIndex: charIndex)
                WorkspaceStore.shared.sessionScrollLineDidChange(
                    docID: self.document.id, line: line)
            }
        }

        /// Defer the focus-target apply until the text view is
        /// attached to a window and has completed an initial layout
        /// pass. TextKit 2's `scrollRangeToVisible` silently no-ops if
        /// the view isn't yet onscreen — which is exactly the case
        /// during the first runloop tick after `makeNSView`.
        /// Retry a bounded number of times before giving up.
        private func scheduleApply(_ target: EditorFocusTarget, attempt: Int = 0) {
            DispatchQueue.main.async { [weak self] in
                guard let self, let textView = self.textView else { return }
                if textView.window == nil {
                    if attempt < 30 { // ~30 * 16ms ≈ 0.5s ceiling
                        self.scheduleApply(target, attempt: attempt + 1)
                    }
                    return
                }
                // Force TextKit 2 layout for the visible viewport so
                // scrollRangeToVisible has real geometry.
                if let tlm = textView.textLayoutManager,
                   let content = tlm.textContentManager {
                    tlm.ensureLayout(for: content.documentRange)
                }
                self.apply(focusTarget: target, in: textView)
                // Clearing here published-changes-in-view-update if we
                // were still in a SwiftUI update. Hop once more.
                DispatchQueue.main.async {
                    self.document.pendingFocusTarget = nil
                }
            }
        }

        private func apply(focusTarget target: EditorFocusTarget,
                           in textView: LiveRenderTextView) {
            switch target {
            case let .caret(line, column):
                let location = textView.string.nsLocation(forLine: line, column: column)
                let range = NSRange(location: location, length: 0)
                textView.setSelectedRange(range)
                textView.scrollRangeToVisible(range)
            }
        }

        // MARK: - Text changes from the user

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? LiveRenderTextView,
                  let storage = textView.textStorage else { return }
            // D17: storage is the rendered form (cell paragraphs for
            // tables, source-text for non-tables). Serialize the
            // storage back to canonical markdown and update
            // `document.source`. We deliberately do NOT call
            // `renderCurrentText` here — that would replace storage
            // and reset the user's caret on every keystroke.
            // Storage stays internally consistent for editing; source
            // is updated incrementally so save/load round-trip
            // correctly.
            let serialized = TK1Serializer.serialize(storage)
            if document.source != serialized {
                // Suppress the Combine sink loop: setting source
                // would normally trigger wireDocumentSubscription's
                // sink → renderCurrentText → reset caret. Mark this
                // assignment as "from-edit" so the sink can short-
                // circuit.
                isApplyingUserEditToSource = true
                defer { isApplyingUserEditToSource = false }
                document.source = serialized
            }
            ruler?.invalidate()
        }

        /// D17 — set during `textDidChange` while we sync the user's
        /// edit back into `document.source`. The wireDocumentSubscription
        /// sink reads this to skip the re-render that would otherwise
        /// fire on every keystroke and reset the caret.
        var isApplyingUserEditToSource: Bool = false

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let textView = notification.object as? LiveRenderTextView else { return }
            cursorTracker.updateVisibility(in: textView)
        }

        // MARK: - Rendering

        func renderCurrentText(in textView: LiveRenderTextView,
                               source sourceOverride: String? = nil) {
            guard let textStorage = textView.textStorage else { return }
            // D17: render from `document.source` (the canonical
            // markdown), NOT from `textStorage.string`. After the user
            // types in a cell, storage's text differs from source for
            // the table region; rendering from storage here would
            // double-encode. The renderer is called only on full
            // refresh paths (initial open, external file change), so
            // pulling source directly is the right semantic.
            let source = sourceOverride ?? document.source
            // D24 phase 4 — pass live container width to the renderer so
            // table column distribution tracks the actual editor viewport.
            // Falls back to 800pt when the container is mid-attach (the
            // default container size is .greatestFiniteMagnitude before
            // AppKit lays out the text view). The scroll view's
            // frameDidChange observer (subscribeToReflowTriggers) catches
            // the initial layout and triggers a corrective reflow.
            let rawWidth = textView.textContainer?.containerSize.width ?? 800
            let viewportWidth: CGFloat
            if rawWidth >= .greatestFiniteMagnitude || rawWidth <= 0 {
                NSLog("[D24] renderCurrentText: container width=%.0f, falling back to 800pt; awaiting frameDidChange-triggered reflow", rawWidth)
                viewportWidth = 800
            } else {
                viewportWidth = rawWidth
            }
            let result = document.documentType.render(
                source, viewportWidth: viewportWidth)

            // Preserve the user's selection across the storage replace
            // so cursor position is stable when an external edit fires
            // a re-render.
            let prevSelection = textView.selectedRange()

            textStorage.beginEditing()
            textStorage.setAttributedString(result.attributedString)
            textStorage.endEditing()

            // Clamp the selection to the new storage length and re-
            // apply. This is best-effort — storage length may have
            // changed (table replacements shift offsets); for D17's
            // full-refresh paths the user wasn't actively typing so
            // exact preservation isn't essential.
            let clampedLoc = min(prevSelection.location, textStorage.length)
            let clampedLen = min(prevSelection.length,
                                 textStorage.length - clampedLoc)
            textView.setSelectedRange(NSRange(location: clampedLoc,
                                              length: clampedLen))

            cursorTracker.invalidate()
            cursorTracker.collapseAllDelimiters(in: textView)
            cursorTracker.updateVisibility(in: textView)
        }
    }
}
