import AppKit
import Testing
@testable import NotchNotes

@MainActor
struct NoteDotsPressTests {
    private let start = CGPoint(x: 400, y: 900)

    @Test func usesTheExistingDragThreshold() {
        let tracker = TopBarPressTracker(start: start)
        #expect(tracker.threshold == NotchGeometry.dragDetachThreshold)
    }

    @Test func pressWithoutMovementIsAClick() {
        let tracker = TopBarPressTracker(start: start)
        #expect(tracker.outcome == .click)
    }

    @Test func smallJitterStaysAClick() {
        var tracker = TopBarPressTracker(start: start)
        #expect(tracker.move(to: CGPoint(x: 403, y: 896)) == false)
        #expect(tracker.move(to: CGPoint(x: 400, y: 891)) == false) // 9pt
        #expect(tracker.outcome == .click)
    }

    @Test func crossingTheThresholdStartsADragExactlyOnce() {
        var tracker = TopBarPressTracker(start: start)
        #expect(tracker.move(to: CGPoint(x: 400, y: 895)) == false)
        #expect(tracker.move(to: CGPoint(x: 400, y: 890)) == true) // 10pt down
        #expect(tracker.move(to: CGPoint(x: 400, y: 860)) == false)
        #expect(tracker.outcome == .drag)
    }

    @Test func draggingBackToTheStartIsStillADrag() {
        // Releasing after a drag must never switch notes.
        var tracker = TopBarPressTracker(start: start)
        _ = tracker.move(to: CGPoint(x: 430, y: 900))
        _ = tracker.move(to: start)
        #expect(tracker.outcome == .drag)
    }

    @Test func distanceIsMeasuredInAnyDirection() {
        var diagonal = TopBarPressTracker(start: start)
        #expect(diagonal.move(to: CGPoint(x: 406, y: 908)) == true) // 6-8-10
        var short = TopBarPressTracker(start: start)
        #expect(short.move(to: CGPoint(x: 406, y: 907)) == false)
        #expect(short.outcome == .click)
    }
}

@MainActor
struct NoteDotsWindowTests {
    @Test func singleNoteShowsOnlyTheCapsule() {
        let window = NoteDotsLayout.visibleWindow(count: 1, current: 0)
        #expect(window.range == 0..<1)
        #expect(!window.shrinksLeading && !window.shrinksTrailing)
    }

    @Test func noNotesShowsNothing() {
        #expect(NoteDotsLayout.visibleWindow(count: 0, current: 0).range.isEmpty)
    }

    @Test func upToSevenNotesShowsEveryDotUnshrunk() {
        for count in 1...7 {
            for current in 0..<count {
                let window = NoteDotsLayout.visibleWindow(count: count, current: current)
                #expect(window.range == 0..<count)
                #expect(!window.shrinksLeading && !window.shrinksTrailing)
            }
        }
    }

    @Test func twelveNotesAtTheStartShrinkOnlyTheTrailingEnd() {
        let window = NoteDotsLayout.visibleWindow(count: 12, current: 0)
        #expect(window.range == 0..<7)
        #expect(!window.shrinksLeading)
        #expect(window.shrinksTrailing)
    }

    @Test func twelveNotesInTheMiddleCenterTheCurrentNote() {
        let window = NoteDotsLayout.visibleWindow(count: 12, current: 6)
        #expect(window.range == 3..<10)
        #expect(window.shrinksLeading && window.shrinksTrailing)
    }

    @Test func twelveNotesAtTheEndShrinkOnlyTheLeadingEnd() {
        let window = NoteDotsLayout.visibleWindow(count: 12, current: 11)
        #expect(window.range == 5..<12)
        #expect(window.shrinksLeading)
        #expect(!window.shrinksTrailing)
    }

    @Test func windowAlwaysHoldsTheCurrentNoteAndAtMostSevenDots() {
        for count in 1...30 {
            for current in 0..<count {
                let window = NoteDotsLayout.visibleWindow(count: count, current: current)
                #expect(window.range.contains(current))
                #expect(window.range.count == min(count, 7))
                #expect(window.range.lowerBound >= 0 && window.range.upperBound <= count)
                #expect(window.shrinksLeading == (window.range.lowerBound > 0))
                #expect(window.shrinksTrailing == (window.range.upperBound < count))
                if count > 7, current >= 3, current < count - 3 {
                    #expect(current - window.range.lowerBound == 3)
                }
            }
        }
    }

    @Test func outOfRangeCurrentIndexIsClamped() {
        let window = NoteDotsLayout.visibleWindow(count: 12, current: 40)
        #expect(window.range == 5..<12)
    }
}

@MainActor
struct NoteDotsLayoutTests {
    private let barWidth: CGFloat = 480
    private let centerY: CGFloat = 14

    @Test func dotsAreCenteredWithTheConfiguredSizes() {
        let layout = NoteDotsLayout(count: 4, current: 1, barWidth: barWidth, centerY: centerY)
        let style = NoteDotsStyle.self
        let expectedWidth = style.capsuleCellWidth + 3 * style.dotCellWidth + 2 * style.trackHorizontalPadding
        #expect(abs(layout.trackFrame.width - expectedWidth) < 0.001)
        #expect(abs(layout.trackFrame.midX - barWidth / 2) < 0.001)
        #expect(layout.dots[1].visibleSize(hovered: false) == style.capsuleSize)
        #expect(layout.dots[0].visibleSize(hovered: false) == CGSize(width: style.dotSize, height: style.dotSize))
        #expect(layout.dots[1].visibleSize(hovered: true) == style.capsuleHoverSize)
        #expect(layout.dots[0].visibleSize(hovered: true) == CGSize(width: style.dotHoverSize, height: style.dotHoverSize))
        // A visible gap of about 6pt between plain dots.
        #expect(abs(style.dotCellWidth - style.dotSize - 6) < 0.001)
    }

    @Test func clickingEachDotCenterHitsThatNote() {
        let layout = NoteDotsLayout(count: 12, current: 6, barWidth: barWidth, centerY: centerY)
        for dot in layout.dots where dot.isVisible {
            #expect(layout.hitIndex(at: CGPoint(x: dot.cell.midX, y: centerY)) == dot.index)
        }
    }

    @Test func hitTargetsAreLargerThanTheDotsAndAtLeast20Tall() {
        let layout = NoteDotsLayout(count: 4, current: 0, barWidth: barWidth, centerY: centerY)
        let dot = layout.dots[2]
        #expect(dot.cell.width > NoteDotsStyle.dotHoverSize)
        #expect(NoteDotsStyle.hitHeight >= 20)
        #expect(layout.hitIndex(at: CGPoint(x: dot.cell.midX, y: centerY - 10)) == 2)
        #expect(layout.hitIndex(at: CGPoint(x: dot.cell.midX, y: centerY + 10)) == 2)
        #expect(layout.hitIndex(at: CGPoint(x: dot.cell.minX + 0.5, y: centerY)) == 2)
        #expect(layout.hitIndex(at: CGPoint(x: dot.cell.maxX - 0.5, y: centerY)) == 2)
    }

    @Test func blankAreaAwayFromTheDotsHitsNothing() {
        let layout = NoteDotsLayout(count: 4, current: 0, barWidth: barWidth, centerY: centerY)
        #expect(layout.hitIndex(at: CGPoint(x: 20, y: centerY)) == nil)
        #expect(layout.hitIndex(at: CGPoint(x: barWidth - 20, y: centerY)) == nil)
        #expect(layout.hitIndex(at: CGPoint(x: barWidth / 2, y: centerY + 20)) == nil)
    }

    @Test func hiddenDotsCollapseAndCannotBeHit() {
        let layout = NoteDotsLayout(count: 12, current: 0, barWidth: barWidth, centerY: centerY)
        let visible = layout.dots.filter(\.isVisible).map(\.index)
        #expect(visible == Array(0..<7))
        for dot in layout.dots where !dot.isVisible {
            #expect(dot.cell.width == 0)
        }
        #expect(layout.dots[6].isEdgeShrunk)
        #expect(!layout.dots[0].isEdgeShrunk)
        let hits = Set(stride(from: 0, through: barWidth, by: 0.5).compactMap {
            layout.hitIndex(at: CGPoint(x: $0, y: centerY))
        })
        #expect(hits == Set(0..<7))
    }

    @Test func singleNoteIsOneHittableCapsule() {
        let layout = NoteDotsLayout(count: 1, current: 0, barWidth: barWidth, centerY: centerY)
        #expect(layout.dots.count == 1)
        #expect(layout.dots[0].isCurrent)
        #expect(layout.hitIndex(at: CGPoint(x: barWidth / 2, y: centerY)) == 0)
    }
}
