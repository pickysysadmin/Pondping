//
//  RowFrameTracker.swift
//  Pondping
//

import CoreGraphics

/// Which message rows are on screen, measured from frames (#16).
///
/// The Mac's stand-in for `onScrollVisibilityChange`, which an AppKit-backed
/// `List` answers with "visible" for every row, on screen or not (#8). Each
/// row's global frame and the list's are what the table really draws, so a
/// row counts as on screen when enough of its height is inside the list's
/// frame: the same 60% the iPhone and iPad use.
///
/// A plain class, not `@Observable`: frames change on every scroll tick, and
/// nothing draws from them. It reports to `MessageListModel`, which owns the
/// seen set, every time it measures, not only on a change. A new visit
/// empties the model's set while the same rows stay on screen (the Unread
/// view shares rows with a topic), and a tracker that only reported changes
/// would leave those rows out until they moved.
final class RowFrameTracker {

    /// iOS's `onScrollVisibilityChange(threshold:)` value, so both count
    /// alike.
    nonisolated static let threshold: CGFloat = 0.6

    private var frames: [MessageID: CGRect] = [:]
    private var viewport: CGRect = .null

    func rowFrameChanged(_ id: MessageID, frame: CGRect, model: MessageListModel) {
        frames[id] = frame
        model.rowVisibilityChanged(id, isVisible: Self.isVisible(frame, in: viewport))
    }

    /// The table recycled the row's view, or the row left the list.
    func rowRemoved(_ id: MessageID, model: MessageListModel) {
        frames[id] = nil
        model.rowVisibilityChanged(id, isVisible: false)
    }

    /// The window was resized or the toolbar moved: every row is measured
    /// again.
    func viewportChanged(_ frame: CGRect, model: MessageListModel) {
        viewport = frame
        for (id, rowFrame) in frames {
            model.rowVisibilityChanged(id, isVisible: Self.isVisible(rowFrame, in: frame))
        }
    }

    nonisolated static func isVisible(_ row: CGRect, in viewport: CGRect) -> Bool {
        guard row.height > 0, !viewport.isNull, !viewport.isEmpty else { return false }
        let overlap = row.intersection(viewport)
        guard !overlap.isNull else { return false }
        return overlap.height >= row.height * threshold
    }
}
