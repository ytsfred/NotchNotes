import AppKit
import Foundation
import SwiftUI
import Testing
@testable import NotchNotes

private final class TodayTearLaunchAtLoginStub: LaunchAtLoginControlling {
    var canConfigure = false
    var status: LaunchAtLoginStatus = .notRegistered
    func register() throws {}
    func unregister() throws {}
    func openApprovalSettings() {}
}

@MainActor
@Suite(.serialized)
struct TodayPageTearAnimationTests {
    private func makeTempDir(_ prefix: String = "TodayTear") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Centralized animation parameters & exact prototype curve sampling

    @Test func tearAnimationSamplingMatchesPrototypeKeyframesAndCurves() {
        let cfg = TodayTearAnimationConfig.default

        // t = 0.00s: initial frame
        let f0 = cfg.sampleTear(elapsed: 0.0)
        #expect(f0.slipOpacity == 0)
        #expect(f0.slipScaleY == 0)
        #expect(f0.underlineOpacity == 1)
        #expect(f0.rotationDegrees == 0)
        #expect(f0.offsetX == 0 && f0.offsetY == 0)
        #expect(f0.overallOpacity == 1)
        #expect(f0.isComplete == false)

        // t = 0.22s: checkmark done, underline faded, paper unrolling, ink transitioning
        let fUnroll = cfg.sampleTear(elapsed: 0.22)
        #expect(fUnroll.checkmarkProgress == 1)
        #expect(fUnroll.underlineOpacity == 0)
        #expect(fUnroll.slipOpacity == 1)
        #expect(fUnroll.slipScaleY > 0.3 && fUnroll.slipScaleY < 1.0)
        #expect(fUnroll.inkBlend > 0.3 && fUnroll.inkBlend < 1.0)
        #expect(fUnroll.rotationDegrees == 0)

        // t = 0.34s: slip fully unrolled, ink dark, tear starts
        let fStartTear = cfg.sampleTear(elapsed: 0.34)
        #expect(fStartTear.slipScaleY == 1)
        #expect(fStartTear.inkBlend == 1)
        #expect(abs(fStartTear.rotationDegrees) < 0.01)

        // t = 0.5896s (32% of 0.78s tear): peeled to -5.5 deg, no fall translation yet
        let peelEndTime = cfg.tearDelay + cfg.tearDuration * cfg.peelPhaseFraction
        let fPeel = cfg.sampleTear(elapsed: peelEndTime)
        #expect(abs(fPeel.rotationDegrees - cfg.peelAngleDegrees) < 0.05)
        #expect(abs(fPeel.offsetX) < 0.05 && abs(fPeel.offsetY) < 0.05)
        #expect(fPeel.overallOpacity == 1)

        // t = 0.78s: mid-fall, still opaque, rotated past -5.5 deg and falling down-left
        let fFall = cfg.sampleTear(elapsed: 0.78)
        #expect(fFall.rotationDegrees < cfg.peelAngleDegrees && fFall.rotationDegrees > cfg.fallAngleDegrees)
        #expect(fFall.offsetX < -1 && fFall.offsetY > 20)
        #expect(fFall.overallOpacity == 1)

        // t = 1.12s: end of tear, fully fallen & faded out
        let fEnd = cfg.sampleTear(elapsed: cfg.totalTearDuration)
        #expect(abs(fEnd.rotationDegrees - cfg.fallAngleDegrees) < 0.05)
        #expect(abs(fEnd.offsetX - cfg.fallOffsetX) < 0.05)
        #expect(abs(fEnd.offsetY - cfg.fallOffsetY) < 0.05)
        #expect(fEnd.overallOpacity == 0)
        #expect(fEnd.isComplete == true)
    }

    @Test func promotionAnimationSamplingMatchesPrototypeGrowAndUnderlineDraw() {
        let cfg = TodayTearAnimationConfig.default

        let p0 = cfg.sampleHeroPromotion(elapsed: 0)
        #expect(abs(p0.textOffsetY - cfg.growInitialOffsetY) < 0.01)
        #expect(abs(p0.textScale - cfg.growInitialScale) < 0.01)
        #expect(abs(p0.textOpacity - cfg.growInitialOpacity) < 0.01)
        #expect(p0.underlineTrimEnd == 0)
        #expect(p0.isComplete == false)

        let pMid = cfg.sampleHeroPromotion(elapsed: 0.35)
        #expect(pMid.textOffsetY < cfg.growInitialOffsetY && pMid.textOffsetY > 0)
        #expect(pMid.textScale > cfg.growInitialScale && pMid.textScale < 1.0)
        #expect(pMid.underlineTrimEnd > 0 && pMid.underlineTrimEnd < 1.0)

        let pEnd = cfg.sampleHeroPromotion(elapsed: cfg.promotionTotalDuration)
        #expect(pEnd.textOffsetY == 0)
        #expect(pEnd.textScale == 1)
        #expect(pEnd.textOpacity == 1)
        #expect(pEnd.underlineTrimEnd == 1)
        #expect(pEnd.isComplete == true)
    }

    @Test func tornPaperSlipShapeProducesValidSawtoothBottomEdge() {
        let shape = TornPaperSlipShape(sawtoothPairs: 12, sawtoothDepth: 6)
        let rect = CGRect(x: 0, y: 0, width: 320, height: 68)
        let path = shape.path(in: rect)
        let bounds = path.boundingRect
        #expect(abs(bounds.minX - 0) < 0.1)
        #expect(abs(bounds.minY - 0) < 0.1)
        #expect(abs(bounds.maxX - 320) < 0.1)
        #expect(abs(bounds.maxY - 68) < 0.1)
    }

    // MARK: - Immediate persistence, rapid clicks, interruption & Reduce Motion safety

    @Test func heroTearPersistsImmediatelyHandlesRapidClicksAndSurvivesMidAnimationCollapse() throws {
        let dir = try makeTempDir("TearSafety")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoalStore(baseDirectoryURL: dir)
        let t1 = try #require(store.appendTodo(text: "头一件要撕走的"))
        let t2 = try #require(store.appendTodo(text: "第二件快速连点"))
        let t3 = try #require(store.appendTodo(text: "第三件留下来"))
        store.flush()

        let coordinator = TodayAnimationCoordinator(config: .default)
        let now = Date()

        // 1. Trigger Hero tear on t1 -> MUST persist t1 as done immediately on disk!
        coordinator.completeHero(
            item: t1,
            in: store,
            reduceMotion: false,
            snapshot: TodayHeroTearSnapshot(
                originInRoot: CGPoint(x: 26, y: 14),
                contentWidth: 320,
                contentHeight: 54,
                underlineWidth: 260,
                ringSize: 26,
                ringTopOffset: 10,
                gap: 15,
                font: EditorFontResolver.resolveGoalTitleNSFont(size: 33),
                lineHeight: 45
            ),
            now: now
        )

        // Immediately verify disk persistence BEFORE animation finishes!
        #expect(store.heroTodo?.id == t2.id)
        #expect(store.doneTodos.map(\.id) == [t1.id])
        let diskImmediate = GoalStore(baseDirectoryURL: dir)
        #expect(diskImmediate.heroTodo?.id == t2.id)
        #expect(diskImmediate.doneTodos.map(\.id) == [t1.id])
        #expect(coordinator.activeTearingSlips.count == 1)
        #expect(coordinator.isHoldingHeroSlot == true)

        // 2. Rapidly click secondary t2 while t1 is still mid-tear -> persists t2 immediately, no extra slip!
        coordinator.completeSecondary(item: t2, in: store, reduceMotion: false, now: now.addingTimeInterval(0.15))
        #expect(store.heroTodo?.id == t3.id)
        #expect(store.doneTodos.map(\.id) == [t1.id, t2.id])
        #expect(coordinator.activeTearingSlips.count == 1) // secondary does NOT spawn paper slip
        #expect(coordinator.fadingSecondaryItems.count == 1)

        // 3. Simulate mid-animation collapse / page switch / quit -> clears transient visuals, disk data 100% intact!
        coordinator.cancelAllAnimations()
        #expect(coordinator.activeTearingSlips.isEmpty)
        #expect(coordinator.fadingSecondaryItems.isEmpty)
        #expect(coordinator.isHoldingHeroSlot == false)
        #expect(coordinator.activeHeroPromotion == nil)

        let diskAfterCancel = GoalStore(baseDirectoryURL: dir)
        #expect(diskAfterCancel.heroTodo?.id == t3.id)
        #expect(diskAfterCancel.doneTodos.map(\.id) == [t1.id, t2.id])
    }

    @Test func reduceMotionUsesSimpleFadeInsteadOfPaperTear() throws {
        let dir = try makeTempDir("TearReduceMotion")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = GoalStore(baseDirectoryURL: dir)
        let t1 = try #require(store.appendTodo(text: "减弱动态效果测试"))
        _ = try #require(store.appendTodo(text: "下一条"))

        let coordinator = TodayAnimationCoordinator(config: .default)
        coordinator.completeHero(
            item: t1,
            in: store,
            reduceMotion: true,
            snapshot: TodayHeroTearSnapshot(
                originInRoot: CGPoint(x: 26, y: 14),
                contentWidth: 280,
                contentHeight: 54,
                underlineWidth: 220,
                ringSize: 26,
                ringTopOffset: 10,
                gap: 15,
                font: EditorFontResolver.resolveGoalTitleNSFont(size: 33),
                lineHeight: 45
            ),
            now: Date()
        )

        // Data persisted immediately, NO paper slip spawned, simple fade used instead!
        #expect(store.doneTodos.map(\.id) == [t1.id])
        #expect(coordinator.activeTearingSlips.isEmpty)
        #expect(coordinator.isHoldingHeroSlot == false)
        #expect(coordinator.activeHeroPromotion == nil)
        #expect(coordinator.reducedMotionFadingHero != nil)
    }
}
