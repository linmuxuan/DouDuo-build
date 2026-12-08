import SwiftUI
import UIKit
import QuartzCore

/// 直播横屏弹幕层：只播评论文字，不显示昵称、徽章，也不播礼物 / 进场 / 点赞。
///
/// 位置交给 CoreAnimation 做线性动画（GPU 合成，主线程不逐帧参与），
/// SwiftUI 只在有新消息时喂一次数据，刷新连贯、不丢帧。
/// 本视图的 frame 由外层设为「播放画面的上三分之一」，弹幕从画面右边缘外进入，
/// 一直飞到左边缘外，不会越到画面之外。
struct DYLiveDanmakuView: UIViewRepresentable {
    let events: [DYLiveIMEvent]
    let fontSize: CGFloat
    var lanes: Int = 5
    var speed: CGFloat = 88        // pt/s，恒定速度，长屏也不拖慢

    func makeUIView(context: Context) -> DYLiveDanmakuUIView { DYLiveDanmakuUIView() }

    func updateUIView(_ v: DYLiveDanmakuUIView, context: Context) {
        v.configure(fontSize: fontSize, lanes: lanes, speed: speed)
        v.feed(events)
    }

    static func dismantleUIView(_ v: DYLiveDanmakuUIView, coordinator: ()) { v.stopAll() }
}

/// 只留几 pt 给文字阴影呼吸，不再画胶囊底色：横屏弹幕就是一行纯文字飞过去。
private final class DYPaddedLabel: UILabel {
    var insets = UIEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + insets.left + insets.right,
                      height: s.height + insets.top + insets.bottom)
    }
}

final class DYLiveDanmakuUIView: UIView {
    private var fontSize: CGFloat = 16
    private var laneCount = 5
    private var speed: CGFloat = 88
    private var seen = Set<String>()
    private var laneFreeAt: [CFTimeInterval] = []
    private var flying: [DYPaddedLabel] = []
    private var lastWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 旋转 / 布局变化导致画面宽度大幅变化：清掉旧弹幕，按新画面重排
        if lastWidth > 0, abs(bounds.width - lastWidth) > 40 { stopAll() }
        lastWidth = bounds.width
    }

    func configure(fontSize fs: CGFloat, lanes l: Int, speed s: CGFloat) {
        if fs != fontSize {
            fontSize = fs
            stopAll()
        }
        laneCount = max(1, l)
        speed = max(30, s)
        if laneFreeAt.count != laneCount {
            laneFreeAt = [CFTimeInterval](repeating: 0, count: laneCount)
        }
    }

    func feed(_ events: [DYLiveIMEvent]) {
        // 首次进入横屏 / 刚切过字号：只放最后几条，不把积攒的旧评论一股脑倒出来
        let batch = seen.isEmpty ? Array(events.suffix(4)) : events
        for e in batch {
            // 剔除礼物 / 进场 / 点赞等特效，只播纯评论（含表情）
            guard e.kind == .chat || e.kind == .emoji, !e.text.isEmpty else { continue }
            guard !seen.contains(e.id) else { continue }
            seen.insert(e.id)
            spawn(e)
        }
        if seen.count > 800 { seen = Set(events.suffix(200).map(\.id)) }
    }

    func stopAll() {
        for v in flying {
            v.layer.removeAllAnimations()
            v.removeFromSuperview()
        }
        flying.removeAll()
        laneFreeAt = [CFTimeInterval](repeating: 0, count: laneCount)
    }

    private func spawn(_ e: DYLiveIMEvent) {
        let w = bounds.width
        guard w > 40 else { return }

        let text = attributed(e)
        let label = DYPaddedLabel()
        label.numberOfLines = 1
        // 绝不省略号：宽度按整段文字量出来，长的就让它整条飞过去。
        label.lineBreakMode = .byClipping
        label.attributedText = text
        // 纯文字滚动：不画底色、不画圆角、不裁切（裁切会把文字阴影切掉）。
        // 亮画面上的可读性交给 NSShadow，见 attributed(_:)。
        label.backgroundColor = .clear
        label.layer.cornerRadius = 0
        label.layer.masksToBounds = false

        // sizeToFit() 在刚 init、bounds 还是 0 时会被 lineBreakMode 压出省略号，
        // 改成直接用 NSAttributedString 的无上限排版结果定宽，长评论不再变「……」。
        let unbounded = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        let measured = text.boundingRect(with: unbounded, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        let lw = ceil(measured.width) + label.insets.left + label.insets.right
        let lh = ceil(measured.height) + label.insets.top + label.insets.bottom
        let rowH = lh + 8
        // 上三分之一区域可能只放得下 3~4 条，按实际高度裁轨道，避免溢出画面
        let usable = max(1, Int((bounds.height - 6) / max(rowH, 1)))
        let laneMax = min(laneCount, usable) - 1

        let now = CACurrentMediaTime()
        var lane = 0
        var wait: CFTimeInterval = 0
        for i in 0...max(0, laneMax) {
            let w0 = max(0, laneFreeAt[i] - now)
            if i == 0 || w0 < wait { lane = i; wait = w0 }
        }
        let begin = now + wait
        // 特别长的评论按整条飞，速度不低于「12 秒走完全程」，否则要在屏幕上挂半分钟。
        let actualSpeed = max(speed, (w + lw) / 12)
        if lane < laneFreeAt.count { laneFreeAt[lane] = begin + CFTimeInterval((lw + 22) / actualSpeed) }

        label.frame = CGRect(x: w, y: 6 + CGFloat(lane) * rowH, width: lw, height: lh)
        addSubview(label)
        flying.append(label)

        let travel = CFTimeInterval((w + lw) / actualSpeed)
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = w + lw / 2          // 右边缘外，整条在画面外
        anim.toValue = -lw / 2 - 4           // 左边缘外，整条完全离屏
        anim.duration = travel
        anim.beginTime = begin
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        anim.fillMode = .both
        anim.isRemovedOnCompletion = false
        label.layer.add(anim, forKey: "fly")

        let until = begin - CACurrentMediaTime() + travel + 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, until)) { [weak self, weak label] in
            guard let self, let label else { return }
            label.layer.removeAnimation(forKey: "fly")
            label.removeFromSuperview()
            self.flying.removeAll { $0 === label }
        }
    }

    /// 只拼正文：[表情] 用官方表情图，不加昵称/徽章
    private func attributed(_ e: DYLiveIMEvent) -> NSAttributedString {
        let imgs = MainActor.assumeIsolated { DYEmojiStore.shared.images }
        let shadow = NSShadow()
        // 去掉胶囊底色后，靠双层暗影在亮画面上描出字：近处一层硬边 + 外围一层柔光。
        shadow.shadowColor = UIColor.black.withAlphaComponent(0.95)
        shadow.shadowBlurRadius = 2.5
        shadow.shadowOffset = CGSize(width: 0, height: 1)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: UIColor.white,
            // 负值描边画在字外沿，不吞白字本体；配一层暗影，白底画面也看得清。
            .strokeColor: UIColor.black.withAlphaComponent(0.7),
            .strokeWidth: -1.6,
            .shadow: shadow,
        ]
        let out = NSMutableAttributedString()
        let s = e.text
        var buf = ""
        func flush() {
            guard !buf.isEmpty else { return }
            out.append(NSAttributedString(string: buf, attributes: attrs))
            buf = ""
        }
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "[", let close = s[i...].firstIndex(of: "]"), s.distance(from: i, to: close) <= 14 {
                let name = String(s[i...close])
                if let img = imgs[name] {
                    flush()
                    let att = NSTextAttachment()
                    let scaled = DYEmojiStore.scaled(img, toSide: fontSize + 4)
                    att.image = scaled
                    att.bounds = CGRect(x: 0, y: -3, width: scaled.size.width, height: scaled.size.height)
                    out.append(NSAttributedString(attachment: att))
                    i = s.index(after: close)
                    continue
                }
            }
            buf.append(s[i])
            i = s.index(after: i)
        }
        flush()
        return out
    }
}
