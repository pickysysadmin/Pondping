//
//  MacKeyboardSupportTests.swift
//  PondpingTests
//

import CoreGraphics
import Foundation
import Testing
@testable import Pondping

/// The pure parts of #16: which message Next and Previous open, which rows
/// the Mac counts as on screen, and which offset changes are the reader's.
@Suite("Mac keyboard and seen tracking")
struct MacKeyboardSupportTests {

    nonisolated private static let subscription = UUID()
    nonisolated private static func id(_ n: Int) -> MessageID {
        MessageID(subscriptionID: subscription, ntfyID: "m\(n)")
    }
    private let ids = (0..<6).map(Self.id)

    // MARK: - Next and Previous

    @Test func nextAndPreviousGoFromTheAnchor() {
        #expect(MessageListModel.adjacent(in: ids, to: ids[2], onScreen: [], offset: 1) == ids[3])
        #expect(MessageListModel.adjacent(in: ids, to: ids[2], onScreen: [], offset: -1) == ids[1])
    }

    @Test func theEndsGoNowhere() {
        #expect(MessageListModel.adjacent(in: ids, to: ids[5], onScreen: [], offset: 1) == nil)
        #expect(MessageListModel.adjacent(in: ids, to: ids[0], onScreen: [], offset: -1) == nil)
    }

    /// With nothing open or sticky, the keyboard starts where the eye is.
    @Test func withoutAnAnchorStartFromTheScreen() {
        let onScreen = [ids[2], ids[3], ids[4]]
        #expect(MessageListModel.adjacent(in: ids, to: nil, onScreen: onScreen, offset: 1) == ids[2])
        #expect(MessageListModel.adjacent(in: ids, to: nil, onScreen: onScreen, offset: -1) == ids[4])
    }

    /// Before anything has reported itself on screen, the list's ends.
    @Test func withNothingOnScreenStartFromTheEnds() {
        #expect(MessageListModel.adjacent(in: ids, to: nil, onScreen: [], offset: 1) == ids[0])
        #expect(MessageListModel.adjacent(in: ids, to: nil, onScreen: [], offset: -1) == ids[5])
        #expect(MessageListModel.adjacent(in: [], to: nil, onScreen: [], offset: 1) == nil)
    }

    /// A sticky message a sync has since removed acts as no anchor.
    @Test func aMissingAnchorStartsFromTheScreen() {
        let gone = Self.id(99)
        #expect(MessageListModel.adjacent(in: ids, to: gone, onScreen: [ids[1]], offset: 1) == ids[1])
    }

    // MARK: - Rows on screen

    private let viewport = CGRect(x: 280, y: 52, width: 820, height: 748)

    @Test func aRowInsideTheListIsOnScreen() {
        #expect(RowFrameTracker.isVisible(CGRect(x: 288, y: 300, width: 803, height: 66), in: viewport))
    }

    /// The same 60% iOS's `onScrollVisibilityChange` uses.
    @Test func aRowMostlyOffTheTopIsNot() {
        // 26 of 66 points inside.
        #expect(!RowFrameTracker.isVisible(CGRect(x: 288, y: 12, width: 803, height: 66), in: viewport))
        // 46 of 66.
        #expect(RowFrameTracker.isVisible(CGRect(x: 288, y: 32, width: 803, height: 66), in: viewport))
    }

    /// What an AppKit list reported for a row far below: on screen, it said.
    @Test func aRowFarBelowIsNot() {
        #expect(!RowFrameTracker.isVisible(CGRect(x: 288, y: 2309, width: 803, height: 66), in: viewport))
    }

    @Test func nothingCountsBeforeTheListHasAFrame() {
        #expect(!RowFrameTracker.isVisible(CGRect(x: 288, y: 300, width: 803, height: 66), in: .null))
        #expect(!RowFrameTracker.isVisible(.zero, in: viewport))
    }

    // MARK: - A reader's scroll

    private func sample(offset: CGFloat, content: CGFloat = 3700, inset: CGFloat = 52, container: CGFloat = 748) -> ScrollSample {
        ScrollSample(offset: offset, contentHeight: content, insetTop: inset, containerHeight: container)
    }

    @Test func anOffsetAloneIsTheReader() {
        #expect(sample(offset: 140).isReaderScroll(after: sample(offset: 120)))
    }

    @Test func noMoveIsNoScroll() {
        #expect(!sample(offset: 120).isReaderScroll(after: sample(offset: 120)))
    }

    /// The launch's moves: the toolbar's inset settling, the rows arriving,
    /// the window resizing. Counting these moved every marker (#16).
    @Test func anOffsetThatMovesWithTheLayoutIsNot() {
        #expect(!sample(offset: -52, inset: 52).isReaderScroll(after: sample(offset: -32, inset: 32)))
        #expect(!sample(offset: 297, content: 3700).isReaderScroll(after: sample(offset: -52, content: 0)))
        #expect(!sample(offset: 200, container: 600).isReaderScroll(after: sample(offset: 120)))
    }
}
