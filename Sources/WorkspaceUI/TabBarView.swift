import SwiftUI

/// Horizontal strip of open-document tabs. Each tab has a filename
/// label and a close `×`. Overflow scrolls horizontally per spec OQ
/// #2 default.
struct TabBarView: View {
    @ObservedObject var tabs: TabStore

    var body: some View {
        // D6 finding: a SwiftUI horizontal ScrollView around this
        // HStack swallowed mouse clicks on macOS 15 — tabs rendered
        // but never received tap events. Removing the ScrollView
        // unblocked clicks. Overflow (more tabs than fit) now clips;
        // horizontal-scroll-with-working-clicks is a polish deliverable
        // for later (candidates: chevron dropdown, native NSStackView
        // bridging, or a ScrollView variant with explicit
        // .scrollIndicators / hit-test overrides).
        HStack(spacing: 4) {
            ForEach(Array(tabs.documents.enumerated()), id: \.element.id) { index, doc in
                TabItemView(
                    document: doc,
                    isFocused: tabs.focusedIndex == index,
                    onFocus: { tabs.focus(id: doc.id) },
                    onClose: { tabs.close(id: doc.id) }
                )
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .frame(height: 32)
        .background(Color(nsColor: .windowBackgroundColor))
        .accessibilityIdentifier(AccessibilityIdentifiers.tabBar)
    }
}

private struct TabItemView: View {
    @ObservedObject var document: EditorDocument
    let isFocused: Bool
    let onFocus: () -> Void
    let onClose: () -> Void

    var body: some View {
        // Outer Button owns the tab's focus action. Inner close Button
        // is a sibling inside the label; SwiftUI hit-tests the close
        // button first for its bounds (because it's a nested Button),
        // so the `onFocus` outer action doesn't fire when the user
        // actually clicks the `×`. Both use .buttonStyle(.plain) so
        // neither draws the default button chrome.
        Button(action: onFocus) {
            HStack(spacing: 6) {
                if document.externallyDeleted {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .help("File no longer exists on disk")
                } else if document.externalChangeWhileDirty {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .foregroundStyle(.orange)
                        .help("Changed on disk while you have unsaved edits. Your edits are kept; saving overwrites the disk version.")
                }

                Text(document.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isFocused ? .primary : .secondary)
                    .frame(maxWidth: 160, alignment: .leading)

                // D30 — informational session badge. Visible whenever
                // a session is registered on the tab. Sits alongside
                // (not in place of) the dirty/read-only/saving group;
                // the toolbar Submit button is the only Submit affordance.
                if let interest = document.interestedSessions.first {
                    let badgeHelp = "\(interest.label ?? interest.sessionID) is waiting"
                    Circle()
                        .fill(Color(nsColor: interest.color))
                        .frame(width: 8, height: 8)
                        .help(badgeHelp)
                        .accessibilityIdentifier(AccessibilityIdentifiers.tabSessionBadge(documentID: document.id))
                        .accessibilityLabel("session \(interest.sessionID) waiting")
                }

                // D18 phase 5 / D19 phase 3 — mutually exclusive
                // status indicators on the tab.
                if document.isReadOnly {
                    Text("READ-ONLY")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .stroke(Color.secondary.opacity(0.5),
                                        lineWidth: 0.5)
                        )
                        .help("This document is read-only")
                        .accessibilityLabel("read-only document")
                } else if document.isSaving {
                    ProgressView()
                        .controlSize(.mini)
                        .help("Saving…")
                        .accessibilityLabel("saving")
                } else if document.dirty {
                    // Dirty dot — TextEdit/VS Code convention. Visible
                    // at-a-glance signal that ⌘S has work to do.
                    Text("●")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                        .help("Unsaved changes")
                        .accessibilityLabel("unsaved changes")
                }

                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier(AccessibilityIdentifiers.tabCloseButton(documentID: document.id))
                .accessibilityLabel("Close \(document.displayName)")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isFocused
                          ? Color(nsColor: .controlBackgroundColor)
                          : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(isFocused ? Color.accentColor.opacity(0.6) : Color.secondary.opacity(0.2),
                            lineWidth: isFocused ? 1 : 0.5)
            )
            .contentShape(Rectangle())
            // D25 — hover tooltip with the tab's full canonical path.
            // Applied INSIDE the Button label rather than after
            // `.buttonStyle(.plain)` because SwiftUI's `.help()` on the
            // outer Button doesn't reliably forward to the underlying
            // NSView when the button uses plain style with custom
            // content. Mirrors the working `.help()` placement on the
            // warning-triangle / READ-ONLY badge / dirty-dot leaves.
            // Untitled local tabs fall back to `displayName` so hover
            // still names the tab.
            .help(PathFormatting.absolutePathForCopy(document)
                  ?? document.displayName)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(AccessibilityIdentifiers.tabButton(documentID: document.id))
        .accessibilityLabel(document.displayName)
        // D22 — tab right-click context menu. Mirrors the tree row's
        // D21 affordances but operates on the open document, so the
        // path is reachable without locating the file in the sidebar
        // tree. The dogfood case: another agent opens a file via the
        // CLI/URL surface, and we want to share its link with a third
        // agent without hunting through the tree.
        .contextMenu {
            if let absolute = PathFormatting.absolutePathForCopy(document) {
                Button("Copy Path") {
                    PathFormatting.copyToClipboard(absolute)
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
            }
            if let relative = PathFormatting.relativePathForCopy(document) {
                Button("Copy Relative Path") {
                    PathFormatting.copyToClipboard(relative)
                }
                .keyboardShortcut("c", modifiers: [.command, .option, .shift])
            }
            // D25 — Reveal in File Tree. Expands sidebar ancestors and
            // scrolls to the file's row. If the file is outside any
            // currently-loaded connector tree (Local outside workspace,
            // PM tab with no PM connector, untitled), surfaces a stock
            // NSAlert with the full path.
            Divider()
            Button("Reveal in File Tree") {
                Task { @MainActor in
                    await WorkspaceStore.shared.revealInTree(document: document)
                }
            }
            .accessibilityIdentifier(
                AccessibilityIdentifiers.tabReveal(documentID: document.id))
        }
    }
}
