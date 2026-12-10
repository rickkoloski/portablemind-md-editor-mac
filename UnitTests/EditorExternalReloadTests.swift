//  i07 / i08 (2026-12-10): the front tab showed an external change one
//  write behind. Root cause: `document.$source` (a @Published publisher)
//  emits in willSet, and the editor's sink rendered `document.source`,
//  which still held the OLD text. These tests wire the real chain that
//  EditorContainer.makeNSView wires (EditorDocument + its watcher +
//  Coordinator + LiveRenderTextView), minus SwiftUI, and assert on what
//  the text view actually holds.

import AppKit
import Foundation
import XCTest
@testable import MdEditor

final class EditorExternalReloadTests: XCTestCase {

    private var dir: URL!
    private var file: URL!
    private var document: EditorDocument!
    private var coordinator: EditorContainer.Coordinator!
    private var textView: LiveRenderTextView!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("eer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("doc.md")
        try "Step 0\n".write(to: file, atomically: false, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    /// The wiring EditorContainer.makeNSView does, minus SwiftUI.
    @MainActor
    private func makeChain() {
        document = EditorDocument(url: file, source: "Step 0\n",
                                  documentType: MarkdownDocumentType())
        coordinator = EditorContainer.Coordinator(document: document)
        textView = LiveRenderTextView()
        textView.delegate = coordinator
        coordinator.textView = textView
        coordinator.wireDocumentSubscription()
        coordinator.renderCurrentText(in: textView)
    }

    @MainActor
    private var shown: String { textView.textStorage?.string ?? "" }

    private func waitUntil(_ limit: TimeInterval, _ cond: () -> Bool) -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < limit {
            if cond() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        return cond()
    }

    private func append(_ line: String, atomically: Bool) {
        let text = ((try? String(contentsOf: file, encoding: .utf8)) ?? "") + line + "\n"
        if atomically {
            try! text.write(to: file, atomically: true, encoding: .utf8)
        } else {
            let h = FileHandle(forWritingAtPath: file.path)!
            h.truncateFile(atOffset: 0)
            h.write(text.data(using: .utf8)!)
            h.closeFile()
        }
    }

    /// The marketing-tool repro, asserted on the text view: every step
    /// visible within 0.5 s, never one behind.
    @MainActor
    func testFrontTabShowsEachExternalWriteCurrent() {
        makeChain()
        for n in 1...5 {
            append("Step \(n)", atomically: n % 2 == 0)
            XCTAssertTrue(waitUntil(0.5) { shown.contains("Step \(n)") },
                          "step \(n) not shown within 0.5 s; view tail: \(shown.suffix(30))")
            XCTAssertEqual(document.source, try! String(contentsOf: file, encoding: .utf8))
        }
    }

    /// The sink must render the delivered value, not the property.
    @MainActor
    func testSourceChangeRendersNewValueImmediately() {
        makeChain()
        document.applyExternalText("Step 0\nBrand new line\n")
        XCTAssertTrue(shown.contains("Brand new line"), "rendered stale text: \(shown)")
    }

    /// Unsaved local edits are never replaced by a disk change.
    @MainActor
    func testUnsavedEditsAreKept() {
        makeChain()
        // Simulate a user edit the way textDidChange records it.
        coordinator.isApplyingUserEditToSource = true
        document.source = "Step 0\nmy unsaved edit\n"
        coordinator.isApplyingUserEditToSource = false
        XCTAssertTrue(document.dirty)

        append("Step 1 from an agent", atomically: true)
        XCTAssertTrue(waitUntil(1.0) { document.externalChangeWhileDirty })
        XCTAssertEqual(document.source, "Step 0\nmy unsaved edit\n")
        XCTAssertTrue(document.dirty)
    }

    /// md-editor's own atomic save does not echo back as an external
    /// edit, and a later external write is still shown.
    @MainActor
    func testOwnSaveDoesNotEchoAndWatchingContinues() throws {
        makeChain()
        coordinator.isApplyingUserEditToSource = true
        document.source = "Step 0\nsaved locally\n"
        coordinator.isApplyingUserEditToSource = false
        var saveError: Error?
        var saved = false
        Task { @MainActor in
            do { try await document.save() } catch { saveError = error }
            saved = true
        }
        XCTAssertTrue(waitUntil(2.0) { saved })
        XCTAssertNil(saveError)
        let rendersBefore = shown
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertEqual(shown, rendersBefore, "own save echoed into a re-render")
        XCTAssertFalse(document.dirty)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "Step 0\nsaved locally\n")
        XCTAssertFalse(document.externalChangeWhileDirty)

        append("after own save", atomically: false)
        XCTAssertTrue(waitUntil(0.5) { shown.contains("after own save") })
    }

    @MainActor
    func testDeletionFlagsTab() {
        makeChain()
        try! FileManager.default.removeItem(at: file)
        XCTAssertTrue(waitUntil(2.5) { document.externallyDeleted })
    }
}
