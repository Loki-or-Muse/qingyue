import Foundation
import SwiftUI

// 青阅小光球 v8 分层复刻（2026-12-20，mascot_openbone_v8）
// 素材：83 图层真透明，抽 29 张分层 + 抱书 52 帧 atlas（orb8-*，共约 2.8MB）。
// 不用未实测的 OpenBone Swift 运行时：按 obone 骨骼/插槽坐标在
// 900×1060 画布上 SwiftUI 分层叠放，枢轴旋转自己驱动。
// motion（动作层）与 face（表情层）分离、同一时钟同步切换；
// 背面/rummage 时 face/visor/mouth/正面 glass 直接移出层级，防穿透；
// 巡游/纸片全部由 TimelineView 日期推导，无 Timer/Task，视图销毁即停，无泄漏。

struct OrbV8View: View {
    enum Motion: Equatable {
        case idle, tap, spin, lookLeft, lookRight, shy, earsTouch
        case giveBook, rummage, rummageIn, rummageOut
        /// 复合：rummageIn 转身飞向书架 → rummage 背对翻找循环（+巡游）
        case search
        /// 复合：rummageOut 转回正面 → earsTouch 耳朵相触
        case celebrate
    }

    enum Face: Equatable {
        case happy, open, wink, love, star, dizzy, squint, sleepy, sad
        /// 眨眼中间帧（face 时间线自带），不作常驻表情
        case closed

        var imageName: String {
            switch self {
            case .happy: return "orb8-eyes-happy"
            case .open: return "orb8-eyes-open"
            case .wink: return "orb8-eyes-wink"
            case .love: return "orb8-eyes-love"
            case .star: return "orb8-eyes-star"
            case .dizzy: return "orb8-eyes-dizzy"
            case .squint: return "orb8-eyes-squint"
            case .sleepy: return "orb8-eyes-sleepy"
            case .sad: return "orb8-eyes-sad"
            case .closed: return "orb8-eyes-closed"
            }
        }
    }

    var motion: Motion = .idle
    var face: Face = .happy
    /// 常驻小球：只轻漂浮+眨眼，降帧省电
    var compact = false
    /// 翻找巡游横移幅度（pt）；0 = 原地翻找
    var patrolRange: CGFloat = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// motion/face 任一变化都重置同一起点，两层永远同帧切换
    @State private var start = Date()

    /// AI图书馆接入：phase → motion+face 一一映射（聆听不做专属动作，
    /// 用 idle+open 眼；searching 背对翻找，face 层自动隐藏）。
    init(phase: AIOrbModeView.Phase, embedded: Bool = false) {
        switch phase {
        case .idle:
            motion = .idle; face = .happy
        case .listening:
            motion = .idle; face = .open
        case .searching:
            motion = .search; face = .open
            patrolRange = embedded ? 22 : 34
        case .celebrate:
            motion = .celebrate; face = .star
        case .deliver:
            motion = .giveBook; face = .happy
        }
    }

    init(motion: Motion = .idle, face: Face = .happy,
         compact: Bool = false, patrolRange: CGFloat = 0) {
        self.motion = motion
        self.face = face
        self.compact = compact
        self.patrolRange = patrolRange
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: compact ? 1.0 / 20.0 : 1.0 / 60.0,
                                paused: reduceMotion)) { context in
            let elapsed = reduceMotion ? staticElapsed
                : max(0, context.date.timeIntervalSince(start))
            content(pose(at: elapsed), elapsed: elapsed)
        }
        .aspectRatio(900.0 / 1060.0, contentMode: .fit)
        .onChange(of: motion) { _, _ in start = Date() }
        .onChange(of: face) { _, _ in start = Date() }
        .accessibilityHidden(true)
    }

    /// 减动效时停在可读的静态姿态：递书停末帧，翻找停背面，其余正面待机
    private var staticElapsed: Double {
        switch motion {
        case .giveBook: return 4.1
        case .rummage, .search: return 1.2
        default: return 0
        }
    }

    // MARK: - 姿态（全部由 elapsed 推导，纯函数）

    private struct Pose {
        var bodyX: CGFloat = 0        // 画布坐标偏移
        var bodyY: CGFloat = 0
        var bodyRotation: Double = 0  // 度
        var scaleX: CGFloat = 1
        var scaleY: CGFloat = 1
        var earLeft: Double = 0       // 绕耳根枢轴，度
        var earRight: Double = 0
        var finLeft: Double = 0
        var finRight: Double = 0
        var faceDX: CGFloat = 0
        var faceDY: CGFloat = 0
        var isBack = false
        var shadowScale: CGFloat = 1
        var shadowOpacity: Double = 1
        var patrolX: CGFloat = 0      // pt（视图坐标）
        var patrolY: CGFloat = 0
        var patrolScale: CGFloat = 1
        var bookFrame: Int? = nil
        var papers: [(x: CGFloat, y: CGFloat, rotation: Double, opacity: Double)] = []
    }

    private func pose(at t: Double) -> Pose {
        var p = Pose()
        let amp: CGFloat = compact ? 0.45 : 1
        switch motion {
        case .idle:
            idlePose(&p, t: t, amp: amp)
        case .tap:
            idlePose(&p, t: t, amp: amp)
            let k = envelope(t, duration: 0.9)
            p.bodyY -= 34 * sin(k * .pi)
            p.scaleY *= 1 - 0.10 * sin(k * .pi * 2)
            p.earLeft -= 16 * sin(k * .pi * 2)
            p.earRight += 16 * sin(k * .pi * 2)
            p.finLeft -= 22 * sin(k * .pi)
            p.finRight += 22 * sin(k * .pi)
        case .spin:
            spinPose(&p, t: t, duration: 1.6, turns: 1)
        case .lookLeft, .lookRight:
            idlePose(&p, t: t, amp: amp)
            let dir: CGFloat = motion == .lookLeft ? -1 : 1
            let hold = holdEnvelope(t, duration: 2.2)
            p.faceDX = 30 * dir * hold
            p.bodyRotation = Double(3.5 * dir) * hold
            p.earLeft += Double(6 * dir) * hold
            p.earRight += Double(6 * dir) * hold
        case .shy:
            idlePose(&p, t: t, amp: amp * 0.5)
            let hold = holdEnvelope(t, duration: 3.6)
            p.bodyY += 16 * hold
            p.scaleX *= 1 - 0.04 * hold
            p.scaleY *= 1 - 0.05 * hold
            p.earLeft += 26 * hold
            p.earRight -= 26 * hold
            p.faceDY = 20 * hold
            p.bodyRotation = 2.5 * sin(t * 2 * .pi / 1.8) * hold
        case .earsTouch:
            earsTouchPose(&p, t: t)
        case .giveBook:
            p.bookFrame = bookFrame(at: t)
            p.shadowOpacity = 0
        case .rummageIn:
            turnPose(&p, t: t, toBack: true)
        case .rummageOut:
            turnPose(&p, t: t, toBack: false)
        case .rummage:
            rummagePose(&p, t: t)
        case .search:
            if t < 0.55 {
                turnPose(&p, t: t, toBack: true)
            } else {
                rummagePose(&p, t: t - 0.55)
                patrol(&p, t: t - 0.55)
            }
        case .celebrate:
            if t < 0.55 {
                turnPose(&p, t: t, toBack: false)
            } else {
                earsTouchPose(&p, t: t - 0.55)
            }
        }
        return p
    }

    private func idlePose(_ p: inout Pose, t: Double, amp: CGFloat) {
        let s = sin(t * 2 * .pi / 2.4)
        p.bodyY = -11 * amp * (0.5 + 0.5 * s)
        p.scaleY = 1 + 0.01 * amp * s
        p.earLeft = Double(3 * amp) * sin(t * 2 * .pi / 2.4 + 0.6)
        p.earRight = -Double(3 * amp) * sin(t * 2 * .pi / 2.4 + 0.6)
        p.finLeft = Double(6.4 * amp) * s
        p.finRight = -Double(6.4 * amp) * s
        p.shadowScale = 1 - 0.05 * amp * (0.5 + 0.5 * s)
        p.shadowOpacity = 1 - 0.15 * amp * (0.5 + 0.5 * s)
    }

    /// 整圈转身：scaleX=cos 模拟绕 Y 轴，背面半程换背面图层并藏脸
    private func spinPose(_ p: inout Pose, t: Double, duration: Double, turns: Double) {
        let k = envelope(t, duration: duration)
        let angle = k * turns * 2 * .pi
        p.scaleX = CGFloat(cos(angle))
        p.isBack = cos(angle) < 0
        p.bodyY = -42 * sin(k * .pi)
        p.scaleY = 1 + 0.05 * sin(k * .pi * 2)
        p.earLeft = -14 * sin(k * .pi)
        p.earRight = 14 * sin(k * .pi)
        p.shadowScale = 1 - 0.25 * sin(k * .pi)
        p.shadowOpacity = 1 - 0.35 * sin(k * .pi)
    }

    /// 半圈转身（rummage 进/出 0.55s）：在 scaleX≈0 处切正/背面，不跳变
    private func turnPose(_ p: inout Pose, t: Double, toBack: Bool) {
        let k = min(1, max(0, t / 0.55))
        let eased = k * k * (3 - 2 * k)
        let angle = (toBack ? eased : 1 - eased) * .pi
        p.scaleX = CGFloat(cos(angle)) * (toBack ? 1 - 0.18 * eased : 0.82 + 0.18 * eased)
        p.scaleY = toBack ? 1 - 0.18 * eased : 0.82 + 0.18 * eased
        p.isBack = cos(angle) < 0
        p.bodyY = -30 * (toBack ? eased : 1 - eased)
        p.shadowOpacity = toBack ? 1 - 0.55 * eased : 0.45 + 0.55 * eased
    }

    private func earsTouchPose(_ p: inout Pose, t: Double) {
        idlePose(&p, t: t, amp: 0.4)
        // 1.3s 内耳朵相触两次（触碰-弹开），之后停在轻触姿态
        let cycle = min(t, 1.3)
        let touch = pow(abs(sin(cycle * .pi / 0.65)), 1.5)
        let settle = t > 0.65 ? 0.55 : 0
        let amount = max(touch, settle)
        p.earLeft += 40 * amount
        p.earRight -= 40 * amount
        p.bodyY -= 8 * amount
        p.scaleY *= 1 - 0.03 * amount
        p.finLeft -= 14 * amount
        p.finRight += 14 * amount
    }

    /// 背对翻找 3s 循环：身体左右探、耳鳍扑腾、纸片飞出
    private func rummagePose(_ p: inout Pose, t: Double) {
        p.isBack = true
        let sway = sin(t * 2 * .pi / 1.5)
        p.bodyRotation = 8 * sway
        p.bodyX = 14 * sway
        p.bodyY = -30 + 9 * sin(t * 2 * .pi / 0.75)
        p.scaleX = 0.82
        p.scaleY = 0.82
        p.earLeft = -12 + 15 * sin(t * 2 * .pi / 0.75)
        p.earRight = 12 - 15 * sin(t * 2 * .pi / 0.75 + 0.9)
        p.finLeft = 26 * sin(t * 2 * .pi / 0.6)
        p.finRight = -26 * sin(t * 2 * .pi / 0.6 + 1.2)
        p.shadowScale = 0.8
        p.shadowOpacity = 0.45
        p.papers = papers(at: t)
    }

    /// 飞书架巡游：代码驱动位移+远近缩放（上=远=小），幅度渐入不横跳
    private func patrol(_ p: inout Pose, t: Double) {
        guard patrolRange > 0 else { return }
        let gate = min(1, max(0, t / 0.8))
        let sway = sin(t * 2 * .pi / 4.8)
        let lift = sin(t * 2 * .pi / 2.4)
        p.patrolX = patrolRange * CGFloat(gate * sway)
        p.patrolY = -7 * CGFloat(gate * lift)
        p.patrolScale = 1 - 0.06 * CGFloat(gate * lift)
    }

    private func papers(at t: Double) -> [(x: CGFloat, y: CGFloat, rotation: Double, opacity: Double)] {
        // obone rummage：三张纸片 0.9/1.35/1.8s 起飞，各飞约 1.1s
        let starts: [(Double, CGFloat, Double)] = [(0.9, -1, -300), (1.35, 1, 300), (1.8, -0.45, -120)]
        return starts.compactMap { startAt, dir, spin in
            let local = t.truncatingRemainder(dividingBy: 3) - startAt
            guard local >= 0, local <= 1.1 else { return nil }
            let k = local / 1.1
            return (x: 450 + dir * (60 + 300 * CGFloat(k)),
                    y: 560 - 150 * CGFloat(sin(k * .pi)) + 190 * CGFloat(k * k),
                    rotation: spin * k,
                    opacity: sin(min(1, k * 1.15) * .pi))
        }
    }

    /// 抱书递书 52 帧：前 29 帧 1.71s（约 17fps），后 23 帧 2.3s，停末帧
    private func bookFrame(at t: Double) -> Int {
        if t < 1.7059 { return min(28, Int(t / 1.7059 * 29)) }
        return min(51, 29 + Int((t - 1.7059) / 2.3 * 23))
    }

    private func envelope(_ t: Double, duration: Double) -> Double {
        min(1, max(0, t / duration))
    }

    /// 进-停-出包络（look/shy）：前 25% 进入，后 25% 退出
    private func holdEnvelope(_ t: Double, duration: Double) -> Double {
        let k = envelope(t, duration: duration)
        if k < 0.25 { let u = k / 0.25; return u * u * (3 - 2 * u) }
        if k > 0.75 { let u = (1 - k) / 0.25; return u * u * (3 - 2 * u) }
        return 1
    }

    /// 当前表情（含眨眼）：背面时调用方根本不渲染 face 层
    private func currentFace(at t: Double) -> Face {
        guard face == .happy || face == .open else { return face }
        let cycle = t.truncatingRemainder(dividingBy: 3.2)
        return cycle > 3.08 ? .closed : face
    }

    // MARK: - 分层渲染（900×1060 画布坐标，源自 obone 骨骼/插槽）

    private struct Layer {
        let name: String
        let x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat // 左上角+尺寸
        var anchor = UnitPoint(x: 0.5, y: 0.5)
    }

    private static let shadow = Layer(name: "orb8-shadow", x: 189, y: 900, w: 520, h: 130)
    private static let core = Layer(name: "orb8-core", x: 150, y: 296, w: 601, h: 609)
    private static let glass = Layer(name: "orb8-glass", x: 150, y: 300, w: 601, h: 601)
    private static let glassBack = Layer(name: "orb8-glass-back", x: 150, y: 296, w: 601, h: 609)
    private static let visor = Layer(name: "orb8-visor", x: 211, y: 355, w: 479, h: 402)
    private static let mouth = Layer(name: "orb8-mouth-smile", x: 290, y: 640, w: 400, h: 160)
    private static let eyes = Layer(name: "orb8-eyes-happy", x: 200, y: 440, w: 500, h: 210)
    private static let earLeafL = Layer(name: "orb8-ear-left-leaf", x: 217, y: 127, w: 158, h: 231,
                                        anchor: UnitPoint(x: 0.576, y: 0.97))
    private static let earRingL = Layer(name: "orb8-ear-left-ring", x: 217, y: 127, w: 158, h: 231,
                                        anchor: UnitPoint(x: 0.576, y: 0.97))
    private static let earLeafR = Layer(name: "orb8-ear-right-leaf", x: 529, y: 125, w: 148, h: 232,
                                        anchor: UnitPoint(x: 0.426, y: 0.97))
    private static let earRingR = Layer(name: "orb8-ear-right-ring", x: 529, y: 125, w: 148, h: 232,
                                        anchor: UnitPoint(x: 0.426, y: 0.97))
    private static let finL = Layer(name: "orb8-fin-left", x: 60, y: 645, w: 126, h: 109,
                                    anchor: UnitPoint(x: 0.937, y: 0.477))
    private static let finR = Layer(name: "orb8-fin-right", x: 719, y: 646, w: 119, h: 106,
                                    anchor: UnitPoint(x: 0.05, y: 0.48))

    private func content(_ p: Pose, elapsed: Double) -> some View {
        GeometryReader { proxy in
            let s = proxy.size.width / 900
            ZStack {
                if let frame = p.bookFrame {
                    bookAtlas(frame: frame, scale: s)
                } else {
                    layer(Self.shadow, s)
                        .scaleEffect(p.shadowScale, anchor: .center)
                        .opacity(p.shadowOpacity)
                    character(p, elapsed: elapsed, scale: s)
                        .scaleEffect(x: p.scaleX, y: p.scaleY, anchor: .bottom)
                        .rotationEffect(.degrees(p.bodyRotation), anchor: .bottom)
                        .offset(x: p.bodyX * s, y: p.bodyY * s)
                    ForEach(Array(p.papers.enumerated()), id: \.offset) { _, paper in
                        Image("orb8-paper")
                            .resizable()
                            .frame(width: 90 * s, height: 60 * s)
                            .rotationEffect(.degrees(paper.rotation))
                            .position(x: paper.x * s, y: paper.y * s)
                            .opacity(paper.opacity)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .scaleEffect(p.patrolScale)
            .offset(x: p.patrolX, y: p.patrolY)
        }
    }

    @ViewBuilder
    private func character(_ p: Pose, elapsed: Double, scale s: CGFloat) -> some View {
        ZStack {
            if p.isBack {
                // 背面：耳/鳍背面图层在球后，face/visor/mouth/正面 glass
                // 完全不渲染（防穿透），只留 core + 背面玻璃
                layer(Self.earLeafL, s, name: "orb8-ear-left-leaf-back", angle: p.earLeft)
                layer(Self.earRingL, s, name: "orb8-ear-left-ring-back", angle: p.earLeft)
                layer(Self.earLeafR, s, name: "orb8-ear-right-leaf-back", angle: p.earRight)
                layer(Self.earRingR, s, name: "orb8-ear-right-ring-back", angle: p.earRight)
                layer(Self.finL, s, name: "orb8-fin-left-back", angle: p.finLeft)
                layer(Self.finR, s, name: "orb8-fin-right-back", angle: p.finRight)
                layer(Self.core, s)
                layer(Self.glassBack, s)
            } else {
                layer(Self.core, s)
                layer(Self.visor, s)
                layer(Self.glass, s)
                layer(Self.mouth, s)
                    .offset(x: p.faceDX * 0.6 * s, y: p.faceDY * s)
                layer(Self.eyes, s, name: currentFace(at: elapsed).imageName)
                    .offset(x: p.faceDX * s, y: p.faceDY * s)
                layer(Self.earLeafL, s, angle: p.earLeft)
                layer(Self.earRingL, s, angle: p.earLeft)
                layer(Self.earLeafR, s, angle: p.earRight)
                layer(Self.earRingR, s, angle: p.earRight)
                layer(Self.finL, s, angle: p.finLeft)
                layer(Self.finR, s, angle: p.finRight)
            }
        }
    }

    private func layer(_ l: Layer, _ s: CGFloat, name: String? = nil,
                       angle: Double = 0) -> some View {
        Image(name ?? l.name)
            .resizable()
            .frame(width: l.w * s, height: l.h * s)
            .rotationEffect(.degrees(angle), anchor: l.anchor)
            .position(x: (l.x + l.w / 2) * s, y: (l.y + l.h / 2) * s)
    }

    /// 抱书 atlas：8 列 × 7 行，每帧 480×520，画布内占 (30,46,846,917)
    private func bookAtlas(frame: Int, scale s: CGFloat) -> some View {
        let w = 846 * s, h = 917 * s
        return Image("orb8-book-atlas")
            .resizable()
            .frame(width: w * 8, height: h * 7)
            .offset(x: -CGFloat(frame % 8) * w, y: -CGFloat(frame / 8) * h)
            .frame(width: w, height: h, alignment: .topLeading)
            .clipped()
            .position(x: (30 + 423) * s, y: (46 + 458.5) * s)
    }
}
