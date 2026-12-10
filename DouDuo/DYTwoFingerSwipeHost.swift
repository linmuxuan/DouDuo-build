import SwiftUI
import UIKit

// MARK: - 双指滑动（窗口级）
//
// 为什么挂在窗口上：首页的视频、关注流、直播列表、作者主页各有自己的手势和滚动，
// 一个个去改容易漏、也容易把单指翻页弄坏。窗口上加一个只认「两根手指」的平移识别器，
// 和别的识别器同时识别、不抢单指；只有认定是双指滑动的那一刻，才把同一批触摸上的
// 捏合（铺满）、竖向分页、单指拖动取消掉，避免一次双指滑同时切了视频或改了铺满。
//
// 宿主（首页根视图）用 .dyTwoFingerSwipe(enabled:) 挂上，回调里决定做什么（见 DYTwoFingerSwipe）。

struct DYTwoFingerSwipeInstaller: UIViewRepresentable {
    var enabled: Bool
    var onSwipe: (DYTwoFingerSwipe.Direction) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> DYTwoFingerAnchorView {
        let v = DYTwoFingerAnchorView()
        v.isUserInteractionEnabled = false
        v.coordinator = context.coordinator
        return v
    }

    func updateUIView(_ view: DYTwoFingerAnchorView, context: Context) {
        context.coordinator.enabled = enabled
        context.coordinator.onSwipe = onSwipe
    }

    static func dismantleUIView(_ view: DYTwoFingerAnchorView, coordinator: Coordinator) {
        coordinator.detach()
    }

    final class DYTwoFingerAnchorView: UIView {
        weak var coordinator: Coordinator?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { coordinator?.attach(to: window) } else { coordinator?.detach() }
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var enabled = true
        var onSwipe: (DYTwoFingerSwipe.Direction) -> Void = { _ in }
        private weak var window: UIWindow?
        private var pan: UIPanGestureRecognizer?
        private var startSpread: CGFloat = 0
        private var claimed = false

        func attach(to w: UIWindow) {
            guard window !== w else { return }
            detach()
            let p = UIPanGestureRecognizer(target: self, action: #selector(handle(_:)))
            p.minimumNumberOfTouches = 2
            p.maximumNumberOfTouches = 2
            p.cancelsTouchesInView = false
            p.delaysTouchesBegan = false
            p.delaysTouchesEnded = false
            p.delegate = self
            p.name = "douyin.twoFingerSwipe"
            w.addGestureRecognizer(p)
            window = w
            pan = p
        }

        func detach() {
            if let pan { pan.view?.removeGestureRecognizer(pan) }
            pan = nil
            window = nil
        }

        private func spread(_ g: UIGestureRecognizer) -> CGFloat {
            guard g.numberOfTouches >= 2, let v = g.view else { return 0 }
            let a = g.location(ofTouch: 0, in: v), b = g.location(ofTouch: 1, in: v)
            return hypot(a.x - b.x, a.y - b.y)
        }

        private func ratio(_ g: UIGestureRecognizer) -> CGFloat {
            let now = spread(g)
            // 松手那一帧只剩一根手指，量不出间距：按平移处理
            guard startSpread > 1, now > 1 else { return 1 }
            return now / startSpread
        }

        @objc func handle(_ g: UIPanGestureRecognizer) {
            guard let v = g.view else { return }
            switch g.state {
            case .began:
                startSpread = spread(g)
                claimed = false
            case .changed:
                guard !claimed, DYTwoFingerSwipe.claims(translation: g.translation(in: v), spreadRatio: ratio(g)) else { return }
                claimed = true
                cancelCompetitors(of: g)
            case .ended:
                defer { claimed = false; startSpread = 0 }
                guard let dir = DYTwoFingerSwipe.direction(translation: g.translation(in: v), velocity: g.velocity(in: v),
                                                           spreadRatio: claimed ? 1 : ratio(g)) else { return }
                if !claimed { cancelCompetitors(of: g) }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onSwipe(dir)
            case .cancelled, .failed:
                claimed = false; startSpread = 0
            default: break
            }
        }

        /// 认定是双指滑动：同一批触摸上的捏合 / 滚动分页 / 单指拖动立即取消（开关一次 isEnabled 即取消当前识别）。
        private func cancelCompetitors(of g: UIGestureRecognizer) {
            var seen = Set<ObjectIdentifier>()
            for touchView in touchedViews(g) {
                var node: UIView? = touchView
                while let n = node {
                    for r in n.gestureRecognizers ?? [] where r !== g {
                        let id = ObjectIdentifier(r)
                        guard !seen.contains(id) else { continue }
                        seen.insert(id)
                        guard r is UIPinchGestureRecognizer || r is UIPanGestureRecognizer,
                              r.state == .began || r.state == .changed || r.state == .possible else { continue }
                        r.isEnabled = false
                        r.isEnabled = true
                    }
                    node = n.superview
                }
            }
        }

        private func touchedViews(_ g: UIGestureRecognizer) -> [UIView] {
            guard let w = window, g.numberOfTouches > 0 else { return [] }
            return (0..<g.numberOfTouches).compactMap { w.hitTest(g.location(ofTouch: $0, in: w), with: nil) }
        }

        func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool { enabled }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

extension View {
    /// 首页挂上双指滑动。enabled = false 时识别器不开始（比如搜索、设置、消息盖在上面）。
    func dyTwoFingerSwipe(enabled: Bool, _ onSwipe: @escaping (DYTwoFingerSwipe.Direction) -> Void) -> some View {
        background(DYTwoFingerSwipeInstaller(enabled: enabled, onSwipe: onSwipe).frame(width: 0, height: 0).allowsHitTesting(false))
    }
}
