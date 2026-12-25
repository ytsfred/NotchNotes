import AppKit
import SwiftUI

// MARK: - Cubic Bezier Solver (CSS cubic-bezier(x1, y1, x2, y2))

struct TodayCubicBezier: Equatable, Sendable {
    let x1: Double
    let y1: Double
    let x2: Double
    let y2: Double

    init(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
    }

    func evaluate(_ progress: Double) -> Double {
        let x = min(max(progress, 0), 1)
        if x <= 0 { return 0 }
        if x >= 1 { return 1 }

        // Solve Bx(t) = x via Newton-Raphson with bisection fallback.
        var t = x
        for _ in 0..<6 {
            let bx = sampleCurve(t, p1: x1, p2: x2) - x
            let dx = sampleCurveDerivative(t, p1: x1, p2: x2)
            if abs(bx) < 1e-6 { break }
            if abs(dx) < 1e-6 { break }
            t = min(max(t - bx / dx, 0), 1)
        }
        // Refine with bisection if Newton didn't converge tightly.
        if abs(sampleCurve(t, p1: x1, p2: x2) - x) > 1e-5 {
            var lo = 0.0
            var hi = 1.0
            t = x
            for _ in 0..<14 {
                let bx = sampleCurve(t, p1: x1, p2: x2)
                if abs(bx - x) < 1e-6 { break }
                if bx < x { lo = t } else { hi = t }
                t = (lo + hi) * 0.5
            }
        }
        return sampleCurve(t, p1: y1, p2: y2)
    }

    private func sampleCurve(_ t: Double, p1: Double, p2: Double) -> Double {
        let mt = 1.0 - t
        return 3.0 * mt * mt * t * p1 + 3.0 * mt * t * t * p2 + t * t * t
    }

    private func sampleCurveDerivative(_ t: Double, p1: Double, p2: Double) -> Double {
        let mt = 1.0 - t
        return 3.0 * mt * mt * p1 + 6.0 * mt * t * (p2 - p1) + 3.0 * t * t * (1.0 - p2)
    }
}

// MARK: - Centralized Tear & Promotion Animation Parameters (调参统一放这里)

/// All timing, curve, geometry, and visual parameters for the Today page tear-off,
/// next-item promotion, secondary fade-out, and Reduce Motion animations live here.
struct TodayTearAnimationConfig: Equatable, Sendable {
    static let `default` = TodayTearAnimationConfig()

    // 1. 勾选圆圈填充与对勾描绘
    var ringFillDuration: TimeInterval = 0.16
    var checkmarkDrawDuration: TimeInterval = 0.20

    // 2. 金色下划线淡出
    var underlineFadeDelay: TimeInterval = 0.10
    var underlineFadeDuration: TimeInterval = 0.10

    // 3. 纸条从文字下方铺开
    var slipUnrollDelay: TimeInterval = 0.12
    var slipFadeDuration: TimeInterval = 0.06
    var slipUnrollDuration: TimeInterval = 0.20
    var slipUnrollCurve = TodayCubicBezier(0.2, 0.8, 0.3, 1.0)
    var slipInsetTop: CGFloat = 9
    var slipInsetTrailing: CGFloat = 22
    var slipInsetBottom: CGFloat = 10
    var slipInsetLeading: CGFloat = 14
    var slipSawtoothPairs: Int = 12
    var slipSawtoothDepth: CGFloat = 6
    var slipShadowRadius: CGFloat = 10
    var slipShadowOffsetY: CGFloat = 9

    // 4. 文字变墨色 (#2c2720)
    var inkTransitionDelay: TimeInterval = 0.16
    var inkTransitionDuration: TimeInterval = 0.12

    // 5. 从左边撕开并斜落淡出（锚点右上角 100% 0%）
    var tearDelay: TimeInterval = 0.34
    var tearDuration: TimeInterval = 0.78
    var peelPhaseFraction: Double = 0.32
    var peelAngleDegrees: Double = -5.5
    var peelCurve = TodayCubicBezier(0.3, 0.0, 0.3, 1.0)
    var fallAngleDegrees: Double = -15.0
    var fallOffsetX: CGFloat = -18.0
    var fallOffsetY: CGFloat = 330.0
    var fallCurve = TodayCubicBezier(0.5, 0.0, 0.9, 0.5)
    var fadeOutStartFraction: Double = 0.80

    // 6. 下一条长大补位 & 重画金线
    var promotionDelay: TimeInterval = 0.98
    var growDuration: TimeInterval = 0.44
    var growInitialOffsetY: CGFloat = 36.0
    var growInitialScale: CGFloat = 0.52
    var growInitialOpacity: Double = 0.40
    var growCurve = TodayCubicBezier(0.2, 0.8, 0.2, 1.0)
    var underlineDrawDelay: TimeInterval = 0.20
    var underlineDrawDuration: TimeInterval = 0.55
    var underlineDrawCurve = TodayCubicBezier(0.4, 0.0, 0.2, 1.0)

    // 7. 小字待办勾选淡出（不撕纸）
    var secondaryFadeDelay: TimeInterval = 0.14
    var secondaryFadeDuration: TimeInterval = 0.22
    var secondaryRemovalDelay: TimeInterval = 0.38

    // 8. 减弱动态效果（Reduce Motion）简单淡出
    var reducedMotionFadeDuration: TimeInterval = 0.18

    var totalTearDuration: TimeInterval {
        tearDelay + tearDuration
    }

    var promotionTotalDuration: TimeInterval {
        max(growDuration, underlineDrawDelay + underlineDrawDuration)
    }

    func sampleTear(elapsed rawElapsed: TimeInterval) -> TodayTearFrame {
        let t = max(0, rawElapsed)

        let ringFill = clampedLinear(t, delay: 0, duration: ringFillDuration)
        let checkmark = clampedLinear(t, delay: 0, duration: checkmarkDrawDuration)
        let underlineOpacity = 1.0 - clampedLinear(t, delay: underlineFadeDelay, duration: underlineFadeDuration)

        let slipOpacity = clampedLinear(t, delay: slipUnrollDelay, duration: slipFadeDuration)
        let slipLinear = clampedLinear(t, delay: slipUnrollDelay, duration: slipUnrollDuration)
        let slipScaleY = CGFloat(slipUnrollCurve.evaluate(slipLinear))

        let inkBlend = clampedLinear(t, delay: inkTransitionDelay, duration: inkTransitionDuration)

        // Tear keyframes: 0% -> 32% peel (-5.5deg), 32% -> 100% fall (-18, +330, -15deg), 80% -> 100% opacity 1 -> 0
        var rotation: Double = 0
        var offsetX: CGFloat = 0
        var offsetY: CGFloat = 0
        var overallOpacity: Double = 1

        if t > tearDelay {
            let u = min(max((t - tearDelay) / max(tearDuration, 0.001), 0), 1)
            if u <= peelPhaseFraction {
                let local = u / max(peelPhaseFraction, 0.001)
                let eased = peelCurve.evaluate(local)
                rotation = peelAngleDegrees * eased
            } else {
                let local = (u - peelPhaseFraction) / max(1.0 - peelPhaseFraction, 0.001)
                let eased = fallCurve.evaluate(local)
                rotation = peelAngleDegrees + (fallAngleDegrees - peelAngleDegrees) * eased
                offsetX = fallOffsetX * CGFloat(eased)
                offsetY = fallOffsetY * CGFloat(eased)
            }
            if u >= fadeOutStartFraction {
                let fadeLocal = (u - fadeOutStartFraction) / max(1.0 - fadeOutStartFraction, 0.001)
                overallOpacity = max(0, 1.0 - fadeLocal)
            }
        }

        return TodayTearFrame(
            ringFillProgress: ringFill,
            checkmarkProgress: checkmark,
            underlineOpacity: underlineOpacity,
            slipOpacity: slipOpacity,
            slipScaleY: slipScaleY,
            inkBlend: inkBlend,
            rotationDegrees: rotation,
            offsetX: offsetX,
            offsetY: offsetY,
            overallOpacity: overallOpacity,
            isComplete: t >= totalTearDuration
        )
    }

    func sampleHeroPromotion(elapsed rawElapsed: TimeInterval) -> TodayPromotionFrame {
        let t = max(0, rawElapsed)
        let growLinear = clampedLinear(t, delay: 0, duration: growDuration)
        let growEased = growCurve.evaluate(growLinear)

        let offsetY = growInitialOffsetY * CGFloat(1.0 - growEased)
        let scale = growInitialScale + (1.0 - growInitialScale) * CGFloat(growEased)
        let opacity = growInitialOpacity + (1.0 - growInitialOpacity) * growEased

        let drawLinear = clampedLinear(t, delay: underlineDrawDelay, duration: underlineDrawDuration)
        let drawEased = underlineDrawCurve.evaluate(drawLinear)

        return TodayPromotionFrame(
            textOffsetY: offsetY,
            textScale: scale,
            textOpacity: opacity,
            underlineTrimEnd: CGFloat(drawEased),
            isComplete: t >= promotionTotalDuration
        )
    }

    private func clampedLinear(_ t: TimeInterval, delay: TimeInterval, duration: TimeInterval) -> Double {
        guard t >= delay else { return 0 }
        guard duration > 0 else { return 1 }
        return min(max((t - delay) / duration, 0), 1)
    }
}

struct TodayTearFrame: Equatable, Sendable {
    let ringFillProgress: Double
    let checkmarkProgress: Double
    let underlineOpacity: Double
    let slipOpacity: Double
    let slipScaleY: CGFloat
    let inkBlend: Double
    let rotationDegrees: Double
    let offsetX: CGFloat
    let offsetY: CGFloat
    let overallOpacity: Double
    let isComplete: Bool
}

struct TodayPromotionFrame: Equatable, Sendable {
    let textOffsetY: CGFloat
    let textScale: CGFloat
    let textOpacity: Double
    let underlineTrimEnd: CGFloat
    let isComplete: Bool
}

// MARK: - Torn Paper Slip Shape (Jagged Bottom Edge)

struct TornPaperSlipShape: Shape {
    let sawtoothPairs: Int
    let sawtoothDepth: CGFloat

    init(
        sawtoothPairs: Int = TodayTearAnimationConfig.default.slipSawtoothPairs,
        sawtoothDepth: CGFloat = TodayTearAnimationConfig.default.slipSawtoothDepth
    ) {
        self.sawtoothPairs = max(1, sawtoothPairs)
        self.sawtoothDepth = max(0, sawtoothDepth)
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 1, rect.height > 1 else { return Path() }
        let depth = min(sawtoothDepth, rect.height * 0.4)
        let valleyY = rect.maxY - depth
        let peakY = rect.maxY
        // 25 alternating steps matching prototype's 4% sawtooth polygon
        let segments = sawtoothPairs * 2 + 1
        let stepX = rect.width / CGFloat(segments)

        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: valleyY))

        for i in 1...segments {
            let x = rect.maxX - CGFloat(i) * stepX
            let y = (i % 2 == 1) ? peakY : valleyY
            path.addLine(to: CGPoint(x: x, y: y))
        }

        path.closeSubpath()
        return path
    }
}

// MARK: - Animation Runtime State & Coordinator

struct TodayHeroTearSnapshot {
    let originInRoot: CGPoint
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    let underlineWidth: CGFloat
    let ringSize: CGFloat
    let ringTopOffset: CGFloat
    let gap: CGFloat
    let font: NSFont
    let lineHeight: CGFloat
}

struct TearingHeroVisual: Identifiable {
    let id: UUID
    let todoID: UUID
    let text: String
    let snapshot: TodayHeroTearSnapshot
    let startTime: Date
}

struct FadingSecondaryVisual: Identifiable {
    let id: UUID
    let todoID: UUID
    let text: String
    let originalSecondaryIndex: Int
    let startTime: Date
    let reduceMotion: Bool
}

struct HeroPromotionVisual: Identifiable, Equatable {
    let id: UUID
    let todoID: UUID
    let startTime: Date
}

struct ReducedMotionFadingHeroVisual: Identifiable {
    let id: UUID
    let todoID: UUID
    let text: String
    let snapshot: TodayHeroTearSnapshot
    let startTime: Date
}

@MainActor
final class TodayAnimationCoordinator: ObservableObject {
    let config: TodayTearAnimationConfig

    @Published private(set) var activeTearingSlips: [TearingHeroVisual] = []
    @Published private(set) var fadingSecondaryItems: [FadingSecondaryVisual] = []
    @Published private(set) var activeHeroPromotion: HeroPromotionVisual?
    @Published private(set) var reducedMotionFadingHero: ReducedMotionFadingHeroVisual?
    @Published private(set) var isHoldingHeroSlot: Bool = false
    @Published private(set) var holdingHeroSlotHeight: CGFloat = 0
    /// When the next todo to promote into Hero is actively being edited/composed, promotion is
    /// deferred until editing ends so its `GoalRowNSTextView`, selection, and IME stay intact.
    @Published private(set) var deferredPromotionTodoID: UUID?

    /// Optional deterministic time override (in seconds since animation start) used only
    /// by visual tests / screenshot harnesses to inspect exact mid-tear frames.
    @Published var pinnedElapsedForTesting: TimeInterval?

    /// Optional frame timestamp sink for live real-screen FPS verification.
    var onOverlayFrameRendered: ((CFTimeInterval) -> Void)?

    /// Queried right before promoting a secondary row into Hero so active editing/IME is never torn down.
    var isTodoBeingEdited: ((UUID) -> Bool)?

    private weak var deferredPromotionGoalStore: GoalStore?
    private var deferredPromotionReducesMotion = false
    private var promotionGeneration = 0
    private var scheduledTasks: [Task<Void, Never>] = []

    init(config: TodayTearAnimationConfig = .default) {
        self.config = config
    }

    func completeHero(
        item: GoalTodoItem,
        in goalStore: GoalStore,
        reduceMotion: Bool,
        snapshot: TodayHeroTearSnapshot,
        now: Date = Date()
    ) {
        // 1. Persist immediately BEFORE starting any visual animation (Req 3).
        // If persistence fails, keep the in-memory change for retry & visible error notice,
        // and do NOT pretend success with a tear-off animation.
        guard goalStore.completeTodo(id: item.id) else { return }
        guard goalStore.lastSaveErrorMessage == nil else { return }
        NotchHaptics.perform(.heroTodoTear)

        promotionGeneration += 1
        let gen = promotionGeneration
        activeHeroPromotion = nil

        if reduceMotion {
            if let next = goalStore.heroTodo, isTodoBeingEdited?(next.id) == true {
                isHoldingHeroSlot = true
                holdingHeroSlotHeight = snapshot.contentHeight
                deferredPromotionTodoID = next.id
                deferredPromotionGoalStore = goalStore
                deferredPromotionReducesMotion = true
            } else {
                isHoldingHeroSlot = false
                holdingHeroSlotHeight = 0
            }
            let fadeID = UUID()
            reducedMotionFadingHero = ReducedMotionFadingHeroVisual(
                id: fadeID,
                todoID: item.id,
                text: item.text,
                snapshot: snapshot,
                startTime: now
            )
            let delayNs = UInt64((config.reducedMotionFadeDuration + 0.04) * 1_000_000_000)
            let task = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, let self else { return }
                if self.reducedMotionFadingHero?.id == fadeID {
                    self.reducedMotionFadingHero = nil
                }
            }
            scheduledTasks.append(task)
            return
        }

        // 2. Spawn independent tearing paper slip overlay & hold hero slot until promotionDelay (0.98s).
        let slipID = UUID()
        let visual = TearingHeroVisual(
            id: slipID,
            todoID: item.id,
            text: item.text,
            snapshot: snapshot,
            startTime: now
        )
        activeTearingSlips.append(visual)
        isHoldingHeroSlot = true
        holdingHeroSlotHeight = max(holdingHeroSlotHeight, snapshot.contentHeight)

        // Schedule next-item promotion at 0.98s (matching prototype).
        let promoteDelayNs = UInt64(config.promotionDelay * 1_000_000_000)
        let promoteTask = Task { @MainActor [weak self, weak goalStore] in
            try? await Task.sleep(nanoseconds: promoteDelayNs)
            guard !Task.isCancelled, let self, self.promotionGeneration == gen else { return }
            if let nextHero = goalStore?.heroTodo, self.isTodoBeingEdited?(nextHero.id) == true {
                // Keep the torn paper falling away while keeping the edited secondary row mounted
                // untouched in its existing NSTextView until editing ends.
                self.deferredPromotionTodoID = nextHero.id
                self.deferredPromotionGoalStore = goalStore
                return
            }
            self.finishHeroSlotHoldAndPromote(nextHero: goalStore?.heroTodo)
        }
        scheduledTasks.append(promoteTask)

        // Schedule removal of this specific falling slip once completely faded out.
        let slipCleanupNs = UInt64((config.totalTearDuration + 0.06) * 1_000_000_000)
        let cleanupTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: slipCleanupNs)
            guard !Task.isCancelled, let self else { return }
            self.activeTearingSlips.removeAll { $0.id == slipID }
        }
        scheduledTasks.append(cleanupTask)
    }

    func completeSecondary(
        item: GoalTodoItem,
        secondaryIndex: Int = 0,
        in goalStore: GoalStore,
        reduceMotion: Bool,
        now: Date = Date()
    ) {
        // Persist immediately BEFORE fade-out; do not play success fade if save failed.
        guard goalStore.completeTodo(id: item.id) else { return }
        guard goalStore.lastSaveErrorMessage == nil else { return }

        let fadeID = UUID()
        let ghost = FadingSecondaryVisual(
            id: fadeID,
            todoID: item.id,
            text: item.text,
            originalSecondaryIndex: max(0, secondaryIndex),
            startTime: now,
            reduceMotion: reduceMotion
        )
        fadingSecondaryItems.append(ghost)

        let duration = reduceMotion ? config.reducedMotionFadeDuration : config.secondaryRemovalDelay
        let delayNs = UInt64((duration + 0.03) * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.fadingSecondaryItems.removeAll { $0.id == fadeID }
        }
        scheduledTasks.append(task)
    }

    /// Triggers the subtle grow + underline draw when the very first undone todo is added.
    func triggerFirstHeroEntrance(todoID: UUID, reduceMotion: Bool, now: Date = Date()) {
        guard !reduceMotion else { return }
        let promoID = UUID()
        activeHeroPromotion = HeroPromotionVisual(id: promoID, todoID: todoID, startTime: now)
        let promoEndNs = UInt64((config.promotionTotalDuration + 0.05) * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: promoEndNs)
            guard !Task.isCancelled, let self else { return }
            if self.activeHeroPromotion?.id == promoID {
                self.activeHeroPromotion = nil
            }
        }
        scheduledTasks.append(task)
    }

    func resumeDeferredPromotionIfNeeded(endedTodoID: UUID? = nil) {
        guard let deferredID = deferredPromotionTodoID else { return }
        if let endedTodoID, endedTodoID != deferredID,
           let nextHero = deferredPromotionGoalStore?.heroTodo,
           nextHero.id == deferredID,
           isTodoBeingEdited?(deferredID) == true {
            return
        }
        let store = deferredPromotionGoalStore
        deferredPromotionTodoID = nil
        deferredPromotionGoalStore = nil
        finishHeroSlotHoldAndPromote(nextHero: deferredPromotionReducesMotion ? nil : store?.heroTodo)
        deferredPromotionReducesMotion = false
    }

    private func finishHeroSlotHoldAndPromote(nextHero: GoalTodoItem?) {
        isHoldingHeroSlot = false
        holdingHeroSlotHeight = 0
        guard let nextHero else { return }
        let promoID = UUID()
        activeHeroPromotion = HeroPromotionVisual(
            id: promoID,
            todoID: nextHero.id,
            startTime: Date()
        )
        let promoEndNs = UInt64((config.promotionTotalDuration + 0.05) * 1_000_000_000)
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: promoEndNs)
            guard !Task.isCancelled, let self else { return }
            if self.activeHeroPromotion?.id == promoID {
                self.activeHeroPromotion = nil
            }
        }
        scheduledTasks.append(task)
    }

    func cancelAllAnimations() {
        promotionGeneration += 1
        for task in scheduledTasks {
            task.cancel()
        }
        scheduledTasks.removeAll()
        activeTearingSlips.removeAll()
        fadingSecondaryItems.removeAll()
        activeHeroPromotion = nil
        reducedMotionFadingHero = nil
        deferredPromotionTodoID = nil
        deferredPromotionGoalStore = nil
        deferredPromotionReducesMotion = false
        isHoldingHeroSlot = false
        holdingHeroSlotHeight = 0
    }
}

// MARK: - Torn Paper Slip Overlay View (Unclipped by ScrollView)

struct TearingHeroSlipOverlayView: View {
    let visual: TearingHeroVisual
    let config: TodayTearAnimationConfig
    let pinnedElapsed: TimeInterval?
    var onFrameRendered: ((CFTimeInterval) -> Void)?

    @Environment(\.notchPalette) private var palette

    var body: some View {
        if let pinnedElapsed {
            renderedSlip(elapsed: pinnedElapsed)
        } else {
            TimelineView(.animation) { context in
                let elapsed = max(0, context.date.timeIntervalSince(visual.startTime))
                let _ = notifyFrameIfNeeded()
                renderedSlip(elapsed: elapsed)
            }
        }
    }

    private func notifyFrameIfNeeded() {
        if let onFrameRendered {
            onFrameRendered(CACurrentMediaTime())
        }
    }

    private func renderedSlip(elapsed: TimeInterval) -> some View {
        let frame = config.sampleTear(elapsed: elapsed)
        let snap = visual.snapshot
        let slipLeading = config.slipInsetLeading
        let slipTop = config.slipInsetTop
        let slipTrailing = config.slipInsetTrailing
        let slipBottom = config.slipInsetBottom

        let paperWidth = snap.contentWidth + slipLeading + slipTrailing
        let paperHeight = snap.contentHeight + slipTop + slipBottom

        return ZStack(alignment: .topLeading) {
            // Torn paper slip unrolling downward from top edge (shadow on paper only, keeping ink crisp)
            TornPaperSlipShape(
                sawtoothPairs: config.slipSawtoothPairs,
                sawtoothDepth: config.slipSawtoothDepth
            )
            .fill(palette.todayPaperFill)
            .shadow(
                color: palette.todayPaperShadow.opacity(frame.slipOpacity),
                radius: config.slipShadowRadius,
                x: 0,
                y: config.slipShadowOffsetY
            )
            .frame(width: paperWidth, height: paperHeight)
            .scaleEffect(x: 1, y: max(0.001, frame.slipScaleY), anchor: .top)
            .opacity(frame.slipOpacity)

            // Hero ring + text + fading underline positioned identically over the paper slip
            HStack(alignment: .top, spacing: snap.gap) {
                ZStack {
                    Circle()
                        .fill(palette.todayGold.opacity(frame.ringFillProgress))
                    Circle()
                        .strokeBorder(palette.todayGold, lineWidth: 2.0)
                    TodayCheckmarkGlyph()
                        .trim(from: 0, to: CGFloat(frame.checkmarkProgress))
                        .stroke(
                            palette.todayPaperFill,
                            style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: snap.ringSize * 0.72, height: snap.ringSize * 0.72)
                }
                .frame(width: snap.ringSize, height: snap.ringSize)
                .padding(.top, snap.ringTopOffset)

                VStack(alignment: .leading, spacing: 2) {
                    ZStack(alignment: .topLeading) {
                        Text(visual.text)
                            .font(Font(snap.font))
                            .lineSpacing(max(0, snap.lineHeight - snap.font.pointSize * 1.15))
                            .foregroundStyle(palette.todayHeroText)
                            .opacity(1.0 - frame.inkBlend)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(visual.text)
                            .font(Font(snap.font))
                            .lineSpacing(max(0, snap.lineHeight - snap.font.pointSize * 1.15))
                            .foregroundStyle(palette.todayPaperInk)
                            .opacity(frame.inkBlend)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, TodayEditableTextView.verticalInset)
                    .frame(
                        width: max(40, snap.contentWidth - snap.ringSize - snap.gap),
                        alignment: .leading
                    )

                    GoalUnderlineShape()
                        .stroke(
                            palette.todayGold,
                            style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: snap.underlineWidth, height: 11)
                        .opacity(frame.underlineOpacity)
                }
            }
            .padding(.leading, slipLeading)
            .padding(.top, slipTop)
        }
        .frame(width: paperWidth, height: paperHeight, alignment: .topLeading)
        // Transform-origin = top-right (1.0, 0.0) so negative rotation peels from the LEFT edge!
        .rotationEffect(.degrees(frame.rotationDegrees), anchor: .topTrailing)
        .offset(
            x: snap.originInRoot.x - slipLeading + frame.offsetX,
            y: snap.originInRoot.y - slipTop + frame.offsetY
        )
        .opacity(frame.overallOpacity)
        .allowsHitTesting(false)
    }
}

struct ReducedMotionFadingHeroOverlayView: View {
    let visual: ReducedMotionFadingHeroVisual
    let config: TodayTearAnimationConfig

    @Environment(\.notchPalette) private var palette

    var body: some View {
        TimelineView(.animation) { context in
            let elapsed = max(0, context.date.timeIntervalSince(visual.startTime))
            let progress = min(max(elapsed / max(config.reducedMotionFadeDuration, 0.01), 0), 1)
            let snap = visual.snapshot

            HStack(alignment: .top, spacing: snap.gap) {
                ZStack {
                    Circle().fill(palette.todayGold)
                    TodayCheckmarkGlyph()
                        .stroke(
                            palette.todayPaperFill,
                            style: StrokeStyle(lineWidth: 2.4, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: snap.ringSize * 0.72, height: snap.ringSize * 0.72)
                }
                .frame(width: snap.ringSize, height: snap.ringSize)
                .padding(.top, snap.ringTopOffset)

                Text(visual.text)
                    .font(Font(snap.font))
                    .foregroundStyle(palette.todayHeroText)
                    .padding(.top, TodayEditableTextView.verticalInset)
                    .frame(width: max(40, snap.contentWidth - snap.ringSize - snap.gap), alignment: .leading)
            }
            .offset(x: snap.originInRoot.x, y: snap.originInRoot.y)
            .opacity(1.0 - progress)
            .allowsHitTesting(false)
        }
    }
}

struct FadingSecondaryRowView: View {
    let visual: FadingSecondaryVisual
    let font: NSFont
    let ringSize: CGFloat
    let gap: CGFloat
    let config: TodayTearAnimationConfig

    @Environment(\.notchPalette) private var palette

    var body: some View {
        TimelineView(.animation) { context in
            let elapsed = max(0, context.date.timeIntervalSince(visual.startTime))
            let opacity: Double = {
                if visual.reduceMotion {
                    return max(0, 1.0 - elapsed / max(config.reducedMotionFadeDuration, 0.01))
                }
                guard elapsed >= config.secondaryFadeDelay else { return 1.0 }
                let p = (elapsed - config.secondaryFadeDelay) / max(config.secondaryFadeDuration, 0.01)
                return max(0, 1.0 - p)
            }()

            HStack(alignment: .top, spacing: gap) {
                ZStack {
                    Circle()
                        .fill(palette.todayGold)
                    TodayCheckmarkGlyph()
                        .stroke(
                            palette.todayPaperFill,
                            style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: 12, height: 12)
                }
                .frame(width: ringSize, height: ringSize)
                .padding(.top, 2.5)

                Text(visual.text)
                    .font(Font(font))
                    .foregroundStyle(palette.todaySecondaryText)
                    .padding(.top, TodayEditableTextView.verticalInset)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .opacity(opacity)
            .allowsHitTesting(false)
        }
    }
}
