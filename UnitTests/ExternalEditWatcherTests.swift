//  i07 / i08 (2026-12-10): an open tab must show an external change
//  within ~0.5 s, current (not one write behind), whatever write method
//  the other process used. These tests drive ExternalEditWatcher with
//  each method against a real temp file and assert the delivered text
//  is the file's final content, inside the budget.

import Foundation
import XCTest
@testable import MdEditor

final class ExternalEditWatcherTests: XCTestCase {

    private var dir: URL!
    private var file: URL!
    private var watcher: ExternalEditWatcher!
    private var delivered: [String] = []
    private var deletions = 0

    /// The ticket's budget, from write to delivery.
    private let budget: TimeInterval = 0.5

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("eew-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("doc.md")
        try "Step 0\n".write(to: file, atomically: false, encoding: .utf8)
        delivered = []
        deletions = 0
        watcher = ExternalEditWatcher()
        watcher.onChange = { [unowned self] in self.delivered.append($0) }
        watcher.onDeleted = { [unowned self] in self.deletions += 1 }
        watcher.watch(url: file)
    }

    override func tearDownWithError() throws {
        watcher.stop()
        watcher = nil
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: - Helpers

    private func diskText() -> String {
        (try? String(contentsOf: file, encoding: .utf8)) ?? ""
    }

    private func shell(_ command: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        p.environment = ["F": file.path, "D": dir.path, "PATH": "/usr/bin:/bin"]
        try? p.run()
        p.waitUntilExit()
    }

    /// Spin the main run loop until the last delivery equals the file's
    /// current content, or the budget runs out. Returns the elapsed time.
    @discardableResult
    private func expectCurrent(within limit: TimeInterval, file f: StaticString = #filePath,
                               line: UInt = #line) -> TimeInterval {
        let expected = diskText()
        let start = Date()
        while Date().timeIntervalSince(start) < limit {
            if delivered.last == expected { return Date().timeIntervalSince(start) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTFail("not current within \(limit)s; last delivered tail=\(delivered.last?.suffix(20) ?? "nil"), disk tail=\(expected.suffix(20))",
                file: f, line: line)
        return limit
    }

    private func settle(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // MARK: - Each write method

    func testInPlaceTruncateAndWrite() {   // Python open(p,'w')
        let h = FileHandle(forWritingAtPath: file.path)!
        h.truncateFile(atOffset: 0)
        h.write("Step 0\nStep 1\n".data(using: .utf8)!)
        h.closeFile()
        expectCurrent(within: budget)
    }

    func testShellAppend() {               // echo >> file
        shell("echo 'Step 1' >> \"$F\"")
        expectCurrent(within: budget)
    }

    func testCoordinatedWrite() {          // NSFileCoordinator, same inode
        let c = NSFileCoordinator(filePresenter: nil)
        var err: NSError?
        c.coordinate(writingItemAt: file, options: [], error: &err) { url in
            let h = FileHandle(forWritingAtPath: url.path)!
            h.truncateFile(atOffset: 0)
            h.write("Step 0\nStep 1\n".data(using: .utf8)!)
            h.closeFile()
        }
        XCTAssertNil(err)
        expectCurrent(within: budget)
    }

    func testFoundationAtomicReplace() {   // Claude Code Edit / Write shape
        try! "Step 0\nStep 1\n".write(to: file, atomically: true, encoding: .utf8)
        expectCurrent(within: budget)
    }

    func testSedInPlace() {                // BSD sed -i '' (temp + rename)
        shell("sed -i '' -e 's/Step 0/Step 0 edited/' \"$F\"")
        expectCurrent(within: budget)
    }

    func testTempThenMove() {              // temp + mv
        shell("printf 'Step 0\\nStep 1\\n' > \"$D/tmp\" && mv \"$D/tmp\" \"$F\"")
        expectCurrent(within: budget)
    }

    /// i07: after an atomic replace the watcher must keep working for
    /// every later write, of every kind.
    func testKeepsWatchingAfterRepeatedReplaces() {
        try! "A\n".write(to: file, atomically: true, encoding: .utf8)
        expectCurrent(within: budget)
        shell("echo 'B' >> \"$F\"")
        expectCurrent(within: budget)
        shell("sed -i '' -e 's/A/A2/' \"$F\"")
        expectCurrent(within: budget)
        let h = FileHandle(forWritingAtPath: file.path)!
        h.truncateFile(atOffset: 0); h.write("C\n".data(using: .utf8)!); h.closeFile()
        expectCurrent(within: budget)
        XCTAssertEqual(deletions, 0, "a replace must not be reported as a deletion")
    }

    /// The marketing-tool repro: five steps, each must be current, never
    /// one behind.
    func testReproSequenceNeverOneBehind() {
        for n in 1...5 {
            if n % 2 == 0 {
                shell("echo 'Step \(n)' >> \"$F\"")
            } else {
                try! (diskText() + "Step \(n)\n").write(to: file, atomically: true, encoding: .utf8)
            }
            expectCurrent(within: budget)
            XCTAssertTrue(delivered.last?.hasSuffix("Step \(n)\n") ?? false, "step \(n) one behind")
        }
    }

    /// A burst of writes is debounced into a delivery of the final bytes.
    func testBurstDeliversFinalContent() {
        for n in 1...10 { shell("echo 'Line \(n)' >> \"$F\"") }
        expectCurrent(within: budget)
        settle(0.3)
        XCTAssertTrue(delivered.last?.hasSuffix("Line 10\n") ?? false)
        XCTAssertLessThan(delivered.count, 10, "burst should coalesce")
    }

    // MARK: - Own save, deletion

    /// md-editor's own save (EditorDocument.writeAndRewatch: stop, atomic
    /// write, watch) must not echo back as an external change.
    func testOwnSaveDoesNotEcho() {
        watcher.stop()
        try! "Saved by md-editor\n".write(to: file, atomically: true, encoding: .utf8)
        watcher.watch(url: file)
        settle(0.6)
        XCTAssertTrue(delivered.isEmpty, "own save echoed: \(delivered)")
        // ...and the next external write is still seen.
        shell("echo 'after own save' >> \"$F\"")
        expectCurrent(within: budget)
    }

    func testRealDeletionReported() {
        watcher.reattachTimeout = 0.3
        try! FileManager.default.removeItem(at: file)
        let start = Date()
        while deletions == 0 && Date().timeIntervalSince(start) < 2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        XCTAssertEqual(deletions, 1)
        // A file that comes back is watched again.
        try! "Back\n".write(to: file, atomically: false, encoding: .utf8)
        expectCurrent(within: 2.0)
    }

    // MARK: - Reconcile decision (EditorDocument.applyExternalText)

    func testDecisionIgnoresOwnSaveEcho() {
        XCTAssertEqual(ExternalChangeDecision.decide(diskText: "a", source: "a", lastSavedSource: "a"), .ignore)
    }

    func testDecisionReloadsCleanBuffer() {
        XCTAssertEqual(ExternalChangeDecision.decide(diskText: "b", source: "a", lastSavedSource: "a"), .reload)
    }

    func testDecisionKeepsUnsavedEdits() {
        XCTAssertEqual(ExternalChangeDecision.decide(diskText: "b", source: "a-edited", lastSavedSource: "a"), .keepLocalEdits)
    }

    func testDecisionIgnoresDiskMatchingBuffer() {
        XCTAssertEqual(ExternalChangeDecision.decide(diskText: "x", source: "x", lastSavedSource: "a"), .ignore)
    }
}
