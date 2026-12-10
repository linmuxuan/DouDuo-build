import SwiftUI
import AVFoundation
import CoreImage
import UIKit

/// 视频环境光：从正在播的 AVPlayerItem 取帧（AVPlayerItemVideoOutput），缩成 48px 宽、模糊后铺满背景再压暗。
/// 主色保持黑，颜色跟着画面实时变（TikTok 式）。替代原来的「模糊封面」静态背景。
/// 试过放弃的两条路（2026-11 Duo 真机实测）：
/// - 同一个 AVPlayer 再挂第二个 AVPlayerLayer：第二层一直不出帧（isReadyForDisplay=false）。
/// - 系统 UIBackgroundExtensionView：是把画面边缘镜像拉伸出去，出竖条色带，不是环境光。
enum DYVideoAmbient {
    static let key = "douyin_ambient_dim_v1"
    /// 存的值只区分开关：0 = 关（退回模糊封面），其余 = 开
    static let onLevel = 70
    static let defaultLevel = onLevel
    /// 开着时统一按「暗」压暗
    static let dim: Double = Double(onLevel) / 100
    /// 黑边样式：0 = 延展（画面边缘拉进黑边），1 = 倒影（整帧翻转、糊一点、往外淡出，每秒 6 帧，更省）
    static let styleKey = "douyin_ambient_style_v1"
    static var reflect: Bool { UserDefaults.standard.integer(forKey: styleKey) == 1 }
}

struct DYAmbientBackdrop: UIViewRepresentable {
    @Environment(\.dyHingeClosed) private var hingeClosed
    let player: AVPlayer
    var active: Bool
    var dim: Double
    var fillWidth: Bool
    func makeUIView(context: Context) -> DYAmbientFrameView { DYAmbientFrameView(player: player) }
    func updateUIView(_ v: DYAmbientFrameView, context: Context) {
        v.player = player
        v.dim = dim
        v.fillWidth = fillWidth
        v.hingeClosed = hingeClosed
        v.active = active
    }
}

final class DYAmbientFrameView: UIView {
    var player: AVPlayer
    /// 只有当前页取帧；预加载页、滑走的页停掉，不白耗电
    var active = false { didSet { if active != oldValue { updateLink() } } }
    var dim: Double = 0.45 { didSet { dimView.backgroundColor = UIColor.black.withAlphaComponent(dim) } }
    var fillWidth = true { didSet { if fillWidth != oldValue { setNeedsLayout() } } }
    var hingeClosed = false { didSet { if hingeClosed != oldValue { setNeedsLayout() } } }
    private let imageView = UIImageView()
    private let dimView = UIView()
    private let mirrors = (0..<2).map { _ in DYAmbientMirror() }
    private let spread = CAGradientLayer()
    private var videoAspect: CGFloat = 0
    private var lastFrame: CIImage?
    /// 黑边延展：上一帧累计值（帧间平滑用）和当前延展方向（左右 / 上下），布局定
    private var extendAcc: [Float]?
    private var extendSideways: Bool?
    private var shown = false
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    private weak var attachedItem: AVPlayerItem?
    private var link: CADisplayLink?
    private static let ci = CIContext(options: [.cacheIntermediates: false])
    private static let queue = DispatchQueue(label: "douduo.ambient", qos: .utility)
    /// 上一帧还没处理完就不取新帧（不堆积）
    private var working = false
    /// 当前排版用的是哪种黑边样式（设置里切换后 tick 发现不一致就重排）
    private var appliedReflect = DYAmbientFrameView.reflect
    /// 对照开关：AMBNOMASK 不给全屏光晕挂渐变遮罩
    /// 换图不做淡入淡出：每秒 12 次换图叠 0.3s 过渡会让整屏一直重合成，GPU 大头在这；帧间平滑已在算法里做了。
    /// 对照开关 AMBFADE 恢复旧的淡入淡出
    private static let noFade = !DDPerfExperiment.on("AMBFADE")
    private static let noMask = DDPerfExperiment.on("AMBNOMASK")
    /// 倒影模式：设置里选，或对照开关 AMBREFLECT
    static var reflect: Bool { DDPerfExperiment.on("AMBREFLECT") || DYVideoAmbient.reflect }
    /// 对照开关 AMBONE：光晕、压暗、黑边延展 / 倒影在后台合成一张小图，屏幕上只留一层（不挂遮罩、不叠层）。
    /// 省 GPU，但放大后暗部看得出方块，默认不开
    static let one = DDPerfExperiment.on("AMBONE")
    private let canvasView = UIImageView()
    /// 合成模式下沿用的上一组延展图（静止帧不重算）
    private var lastNear: CGImage?
    private var lastFar: CGImage?
    /// 合成模式下上一张光晕 / 倒影小图：暂停时转屏、展开折叠也能按新布局重合成
    private var lastGlow: CGImage?
    private var lastMirror: CGImage?
    private var composedFor: CGRect = .zero
    private static var loggedPerf = false

    init(player: AVPlayer) {
        self.player = player
        super.init(frame: .zero)
        // 出第一帧之前透明，下面的模糊封面先顶着
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
        imageView.contentMode = .scaleAspectFill
        imageView.layer.magnificationFilter = .linear
        imageView.alpha = 0
        dimView.alpha = 0
        dimView.backgroundColor = UIColor.black.withAlphaComponent(dim)
        if Self.one {
            canvasView.contentMode = .scaleToFill
            canvasView.layer.magnificationFilter = .linear
            canvasView.backgroundColor = .black
            canvasView.isOpaque = true
            canvasView.alpha = 0
            addSubview(canvasView)
        } else {
            addSubview(imageView)
            addSubview(dimView)
            for m in mirrors { m.alpha = 0; addSubview(m) }
            if !Self.noMask { imageView.layer.mask = spread }
        }
        if !Self.loggedPerf {
            Self.loggedPerf = true
            DYLiveModel.log("DDPERF ambient nofade=\(Self.noFade) nomask=\(Self.noMask) reflect=\(Self.reflect) one=\(Self.one)")
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { link?.invalidate(); attachedItem?.remove(output) }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        dimView.frame = bounds
        canvasView.frame = bounds
        layoutMirrors()
        recomposeIfMoved()
    }

    /// 布局变了（转屏、展开折叠、评论区挤压）但没有新帧时，用上一组小图按新位置重合成一次
    private func recomposeIfMoved() {
        guard Self.one, shown, let glow = lastGlow else { return }
        let key = CGRect(origin: CGPoint(x: videoRect?.minX ?? 0, y: videoRect?.minY ?? 0), size: bounds.size)
        guard key != composedFor else { return }
        composedFor = key
        let geo = gapRects(), size = bounds.size, d = CGFloat(dim)
        let mirror = Self.reflect ? lastMirror : nil
        let near = mirror == nil ? lastNear : nil, far = mirror == nil ? lastFar : nil
        Self.queue.async { [weak self] in
            let img = DYAmbientCompose.render(size: size, geo: geo, glow: glow, near: near, far: far, mirror: mirror, dim: d)
            DispatchQueue.main.async { if let img { self?.canvasView.image = UIImage(cgImage: img) } }
        }
    }

    /// 黑边两块的位置：sideways = 左右黑边（a 左 b 右），否则上下（a 上 b 下）；没有黑边返回 nil
    private func gapRects() -> DYAmbientCompose.Geo? {
        guard let v = videoRect else { return nil }
        let horizontal = v.minX > 2 || bounds.maxX - v.maxX > 2
        let vertical = v.minY > 2 || bounds.maxY - v.maxY > 2
        guard horizontal || vertical else { return nil }
        let sideways = horizontal && !(vertical && (bounds.height - v.height) > (bounds.width - v.width))
        if sideways {
            return .init(video: v, sideways: true, a: CGRect(x: 0, y: v.minY, width: v.minX, height: v.height),
                         b: CGRect(x: v.maxX, y: v.minY, width: bounds.maxX - v.maxX, height: v.height))
        }
        return .init(video: v, sideways: false, a: CGRect(x: v.minX, y: 0, width: v.width, height: v.minY),
                     b: CGRect(x: v.minX, y: v.maxY, width: v.width, height: bounds.maxY - v.maxY))
    }

    private var videoRect: CGRect? {
        guard videoAspect > 0, bounds.width > 1, bounds.height > 1 else { return nil }
        let fitted = DYVideoFit.contentSize(container: bounds.size, videoAspect: Double(videoAspect), fillWidth: fillWidth)
        let dx = DYDuoMetrics.closedPortraitVideoOffset(viewport: bounds.size, videoAspect: Double(videoAspect), fills: fillWidth,
                                                        isDuo: DYDuoMetrics.isDuoHardware, isClosed: hingeClosed)
        let dy = DYVideoFit.fitVerticalBias(viewport: bounds.size, fitted: fitted, isDuo: DYDuoMetrics.isDuoHardware)
        return CGRect(x: (bounds.width - fitted.width) / 2 + dx, y: (bounds.height - fitted.height) / 2 + dy,
                      width: fitted.width, height: fitted.height)
    }

    private func layoutSpread(_ v: CGRect, horizontal: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        spread.frame = imageView.bounds
        let full = UIColor.white.cgColor, none = UIColor(white: 1, alpha: 0).cgColor
        if horizontal {
            spread.startPoint = CGPoint(x: 0, y: 0.5); spread.endPoint = CGPoint(x: 1, y: 0.5)
            let a = v.minX / max(bounds.width, 1), b = v.maxX / max(bounds.width, 1)
            spread.locations = [0, NSNumber(value: Double(a)), NSNumber(value: Double(b)), 1]
        } else {
            spread.startPoint = CGPoint(x: 0.5, y: 0); spread.endPoint = CGPoint(x: 0.5, y: 1)
            let a = v.minY / max(bounds.height, 1), b = v.maxY / max(bounds.height, 1)
            spread.locations = [0, NSNumber(value: Double(a)), NSNumber(value: Double(b)), 1]
        }
        spread.colors = [none, full, full, none]
        CATransaction.commit()
    }

    private func layoutMirrors() {
        guard let v = videoRect else {
            for m in mirrors { m.isHidden = true }
            spread.frame = imageView.bounds; spread.colors = [UIColor.white.cgColor, UIColor.white.cgColor]
            return
        }
        let horizontal = v.minX > 2 || bounds.maxX - v.maxX > 2
        let vertical = v.minY > 2 || bounds.maxY - v.maxY > 2
        let sideways = horizontal && !(vertical && (bounds.height - v.height) > (bounds.width - v.width))
        layoutSpread(v, horizontal: sideways)
        if (horizontal || vertical), extendSideways != sideways { extendSideways = sideways; extendAcc = nil; lastNear = nil; lastFar = nil }
        if sideways {
            mirrors[0].place(.left, video: v, gap: CGRect(x: 0, y: v.minY, width: v.minX, height: v.height))
            mirrors[1].place(.right, video: v, gap: CGRect(x: v.maxX, y: v.minY, width: bounds.maxX - v.maxX, height: v.height))
        } else if vertical {
            mirrors[0].place(.top, video: v, gap: CGRect(x: v.minX, y: 0, width: v.width, height: v.minY))
            mirrors[1].place(.bottom, video: v, gap: CGRect(x: v.minX, y: v.maxY, width: v.width, height: bounds.maxY - v.maxY))
        } else {
            for m in mirrors { m.isHidden = true }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachEarly()
        updateLink()
    }

    /// 取帧输出必须在视频「还停着」的时候挂上：给正在起播的 AVPlayerItem 加 VideoOutput 会让播放管线重建，
    /// 画面和声音一起顿一下、往回弹一帧。
    /// 页面一挂载（预热播放器已经接上）就挂，切过去起播时不再动管线。
    private func attachEarly() {
        guard window != nil, let item = player.currentItem, attachedItem !== item else { return }
        attachedItem?.remove(output)
        item.add(output)
        attachedItem = item
    }

    private func updateLink() {
        // 发热（serious 及以上）时停掉环境光取帧：背景留在最后一帧，不再每秒做图像处理（抖音同款发热降载）
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        let primeOnly = !active && window != nil && !shown && !hot
        if (active || primeOnly) && window != nil && !hot && !DDPerfExperiment.off("AMBIENT") {
            guard link == nil else { return }
            let l = CADisplayLink(target: DYAmbientTick(self), selector: #selector(DYAmbientTick.tick))
            // 环境光不用 60 帧，12 帧左右看着就是连续的
            // 处理都在后台队列；黑边延展贴着画面边缘，帧率太低接缝会跟不上画面，取 12 帧
            l.preferredFrameRateRange = Self.reflect
                ? CAFrameRateRange(minimum: 4, maximum: 8, preferred: 6)
                : CAFrameRateRange(minimum: 8, maximum: 15, preferred: 12)
            l.add(to: .main, forMode: .common)
            link = l
        } else {
            link?.invalidate(); link = nil
            // 不再在失活时摘掉输出：摘/挂都会动播放管线，留着直到页面销毁（deinit 里摘）
            if window == nil { attachedItem?.remove(output); attachedItem = nil }
            else { attachEarly() }
        }
    }

    /// 铺满模式下画面盖住整页，没有地方露背景，不取帧
    private var covered: Bool {
        guard let s = player.currentItem?.presentationSize, s.width > 1, s.height > 1,
              bounds.width > 1, bounds.height > 1 else { return false }
        return DYVideoFit.presentation(fillWidth: fillWidth, videoAspect: s.width / s.height,
                                       screenAspect: bounds.width / bounds.height) == .aspectFill
    }

    fileprivate func tick() {
        // 设置里换了黑边样式：当场重排倒影/延展、换取帧帧率，不用等重建页面
        let reflectNow = Self.reflect
        if reflectNow != appliedReflect {
            appliedReflect = reflectNow
            extendAcc = nil
            setNeedsLayout()
            link?.invalidate(); link = nil
            updateLink()
            DYLiveModel.log("DDAMBIENT style reflect=\(reflectNow)")
            return
        }
        // 画面铺满时背景看不见，但桌面姿态的评论区还在等投光，照样取帧
        guard !covered || DYDeskLightHub.wanted, let item = player.currentItem else { return }
        // 秒开高清接管、头部缓存接在线流都会换 item，跟着换
        if attachedItem !== item {
            attachedItem?.remove(output)
            item.add(output)
            attachedItem = item
        }
        let t = player.rate == 0 ? item.currentTime() : output.itemTime(forHostTime: CACurrentMediaTime())
        guard !working, active || !shown, output.hasNewPixelBuffer(forItemTime: t) || (!shown && player.rate == 0),
              let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) else { return }
        // 缩图 + 模糊 + 生成图片放到后台队列（真机：环境光占主线程约 1 成），主线程只换图
        working = true
        let desk = DYDeskLightHub.wanted
        let previous = lastFrame
        let prevExtend = extendAcc
        let boundsAspect = bounds.width / max(bounds.height, 1)
        let fixedAxis = extendSideways
        let one = Self.one
        let geo = one ? gapRects() : nil
        let canvasSize = bounds.size
        let dimNow = CGFloat(dim)
        let keepNear = lastNear, keepFar = lastFar
        Self.queue.async { [weak self] in
            let src = CIImage(cvPixelBuffer: pb)
            let scale = 64 / max(src.extent.width, 1)
            var small = src.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            small = small.transformed(by: CGAffineTransform(translationX: -small.extent.minX, y: -small.extent.minY))
            if let previous, previous.extent.size == small.extent.size {
                small = small.applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: small, kCIInputImageKey: previous, kCIInputTimeKey: 0.35])
                    .cropped(to: small.extent)
            }
            let smoothed = Self.ci.createCGImage(small, from: small.extent).map { CIImage(cgImage: $0) }
            let base = smoothed ?? small
            let glow = base.clampedToExtent().applyingGaussianBlur(sigma: 4).cropped(to: base.extent)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.8])
            let cg = Self.ci.createCGImage(glow, from: base.extent)
            let proj = desk ? DYDeskProjection.render(src, ci: Self.ci) : nil
            let aspect = src.extent.width / max(src.extent.height, 1)
            // 倒影模式：整帧小图糊一点、压一点亮度，两侧翻转贴进黑边，不做逐像素延展
            let reflectImage: CGImage? = Self.reflect
                ? Self.ci.createCGImage(base.clampedToExtent().applyingGaussianBlur(sigma: 3.2).cropped(to: base.extent)
                    .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1.3])
                    .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.05]), from: base.extent)
                : nil
            // 黑边延展：画面最外侧一条镜像拉进黑边，贴边同亮度、越外越糊越暗
            let sideways = fixedAxis ?? (aspect < boundsAspect)
            let ext = Self.reflect ? nil : DYAmbientExtend.render(src, ci: Self.ci, sideways: sideways, prev: prevExtend)
            // 合成模式：一张小图包含光晕、压暗、黑边，主线程只换这一张
            var composed: CGImage?
            var near = keepNear, far = keepFar
            if one {
                if let ext, ext.sideways == geo?.sideways, let a = ext.near, let b = ext.far { near = a; far = b }
                composed = DYAmbientCompose.render(size: canvasSize, geo: geo, glow: cg,
                                                   near: reflectImage == nil ? near : nil, far: reflectImage == nil ? far : nil,
                                                   mirror: reflectImage, dim: dimNow)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.working = false
                self.lastFrame = smoothed
                if abs(aspect - self.videoAspect) > 0.01 { self.videoAspect = aspect; self.setNeedsLayout() }
                if one {
                    self.lastNear = near; self.lastFar = far
                    if let cg { self.lastGlow = cg }
                    self.lastMirror = reflectImage
                    self.composedFor = CGRect(origin: CGPoint(x: geo?.video.minX ?? 0, y: geo?.video.minY ?? 0), size: canvasSize)
                    if let ext, ext.sideways == (self.extendSideways ?? sideways) { self.extendAcc = ext.acc }
                    if let composed { self.canvasView.image = UIImage(cgImage: composed) }
                } else {
                if let cg { self.swap(self.imageView, UIImage(cgImage: cg)) }
                if let mg = reflectImage {
                    for m in self.mirrors { m.show(UIImage(cgImage: mg), animated: self.shown && !Self.noFade) }
                }
                if let ext, ext.sideways == (self.extendSideways ?? sideways) {
                    self.extendAcc = ext.acc
                    if let a = ext.near, let b = ext.far {
                        self.mirrors[0].show(UIImage(cgImage: a), animated: self.shown && !Self.noFade)
                        self.mirrors[1].show(UIImage(cgImage: b), animated: self.shown && !Self.noFade)
                    }
                }
                }
                if let proj { DYDeskLightHub.publish(proj.image, glow: proj.glow, aspect: aspect) }
                if !self.shown, cg != nil {
                    self.shown = true
                    let reveal = {
                        self.imageView.alpha = 0.4; self.dimView.alpha = 1; self.canvasView.alpha = 1
                        for m in self.mirrors { m.alpha = 1 }
                    }
                    if self.active {
                        UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction], animations: reveal)
                    } else {
                        reveal()
                        self.updateLink()
                    }
                    DYLiveModel.log("DDAMBIENT ready active=\(self.active) rate=\(self.player.rate)")
                }
            }
        }
    }

    private func swap(_ view: UIImageView, _ image: UIImage) {
        if shown && !Self.noFade {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.3
            view.layer.add(t, forKey: "ambient")
        }
        view.image = image
    }
}

/// 黑边里的一块延展图：图已按屏幕方向排好（贴画面的一侧在内），直接拉伸铺满黑边
final class DYAmbientMirror: UIView {
    enum Side { case left, right, top, bottom }
    private let box = UIView()
    private let imageView = UIImageView()
    private let fade = CAGradientLayer()
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        clipsToBounds = true
        imageView.contentMode = .scaleToFill
        imageView.layer.magnificationFilter = .linear
        box.addSubview(imageView)
        addSubview(box)
    }
    required init?(coder: NSCoder) { fatalError() }

    func place(_ side: Side, video: CGRect, gap: CGRect) {
        isHidden = gap.width < 2 || gap.height < 2
        guard !isHidden else { return }
        frame = gap
        guard DYAmbientFrameView.reflect else {
            layer.mask = nil
            box.transform = .identity
            box.frame = bounds
            imageView.frame = box.bounds
            return
        }
        // 倒影：整帧按画面大小翻转贴在黑边里，贴画面一侧 0.4 透明度，往外淡到 0
        if layer.mask !== fade { layer.mask = fade }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = bounds
        switch side {
        case .left: fade.startPoint = CGPoint(x: 1, y: 0.5); fade.endPoint = CGPoint(x: 0, y: 0.5)
        case .right: fade.startPoint = CGPoint(x: 0, y: 0.5); fade.endPoint = CGPoint(x: 1, y: 0.5)
        case .top: fade.startPoint = CGPoint(x: 0.5, y: 1); fade.endPoint = CGPoint(x: 0.5, y: 0)
        case .bottom: fade.startPoint = CGPoint(x: 0.5, y: 0); fade.endPoint = CGPoint(x: 0.5, y: 1)
        }
        fade.colors = [UIColor(white: 1, alpha: 0.4).cgColor, UIColor(white: 1, alpha: 0.12).cgColor, UIColor(white: 1, alpha: 0).cgColor]
        fade.locations = [0, 0.4, 1]
        CATransaction.commit()
        let w = video.width, h = video.height
        box.transform = .identity
        switch side {
        case .left: box.frame = CGRect(x: gap.width - w, y: 0, width: w, height: h)
        case .right: box.frame = CGRect(x: 0, y: 0, width: w, height: h)
        case .top: box.frame = CGRect(x: 0, y: gap.height - h, width: w, height: h)
        case .bottom: box.frame = CGRect(x: 0, y: 0, width: w, height: h)
        }
        box.transform = (side == .left || side == .right) ? CGAffineTransform(scaleX: -1, y: 1) : CGAffineTransform(scaleX: 1, y: -1)
        imageView.frame = box.bounds
    }

    func show(_ image: UIImage, animated: Bool) {
        if animated {
            let t = CATransition()
            t.type = .fade
            t.duration = DYAmbientFrameView.reflect ? 0.3 : 0.1
            imageView.layer.add(t, forKey: "ambient")
        }
        imageView.image = image
    }
}

/// 黑边延展（GuoDuo TV 同款算法）：取画面外侧 strip 宽度镜像拉伸到黑边，
/// 第 x 列（0 = 贴画面）在轻糊 / 重糊之间按 sqrt 过渡，亮度从 1 降到 edge；帧间平滑防抖，切镜头直切，静止不重画。
enum DYAmbientExtend {
    static let capShort = 36, side = 32
    static let strip: Float = 0.3, smooth: Float = 0.45, still: Float = 1.5, cut: Float = 24, edge: Float = 0.42

    struct Result { let sideways: Bool; let near: CGImage?; let far: CGImage?; let acc: [Float] }
    private static var blankRun = 0

    /// near = 左 / 上，far = 右 / 下；静止帧返回 near/far 为 nil（沿用上一帧）；全黑过渡帧返回 nil
    static func render(_ src: CIImage, ci: CIContext, sideways: Bool, prev: [Float]?) -> Result? {
        let ext = src.extent
        guard ext.width > 1, ext.height > 1 else { return nil }
        let scale = CGFloat(capShort) / min(ext.width, ext.height)
        let W = max(8, Int((ext.width * scale).rounded())), H = max(8, Int((ext.height * scale).rounded()))
        var small = src.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / ext.width, y: CGFloat(H) / ext.height))
        small = small.transformed(by: CGAffineTransform(translationX: -small.extent.minX, y: -small.extent.minY))
        guard let cg = ci.createCGImage(small, from: CGRect(x: 0, y: 0, width: W, height: H)) else { return nil }
        var px = [UInt8](repeating: 0, count: W * H * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                                      space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
            return true
        }
        guard ok else { return nil }
        let n = W * H
        // 换源 / 起播的几帧全黑不拿来铺（否则两侧先暗一下）；真黑场连续 4 帧以上照常跟着变暗
        var sum = 0
        for i in 0..<n { sum += Int(px[i * 4]) + Int(px[i * 4 + 1]) + Int(px[i * 4 + 2]) }
        let blank = sum < n * 3 * 4
        blankRun = blank ? blankRun + 1 : 0
        if blank && blankRun < 4 { return nil }

        var near = (0..<3).map { k in (0..<n).map { Float(px[$0 * 4 + k]) } }
        blur(&near, W, H, radius: 1, passes: 2)
        var far = near
        blur(&far, W, H, radius: 3, passes: 3)

        // 沿延展方向的长度 L、行数 lines；sample(k, line, pos)
        let L = sideways ? W : H, lines = sideways ? H : W
        func at(_ ch: [Float], _ line: Int, _ pos: Float) -> Float {
            let p0 = Int(pos), p1 = min(L - 1, p0 + 1), f = pos - Float(p0)
            let i0 = sideways ? line * W + p0 : p0 * W + line
            let i1 = sideways ? line * W + p1 : p1 * W + line
            return ch[i0] * (1 - f) + ch[i1] * f
        }
        let span = max(1, strip * Float(L) - 1)
        // out[((line * side + x) * 3 + k) * 2 + {0 近侧, 1 远侧}]
        var out = [Float](repeating: 0, count: 2 * 3 * side * lines)
        for x in 0..<side {
            let u = Float(x) / Float(side - 1), m = u.squareRoot(), g = 1 - (1 - edge) * u.squareRoot()
            let sa = u * span, sb = Float(L - 1) - sa
            for line in 0..<lines { for k in 0..<3 {
                let o = ((line * side + x) * 3 + k) * 2
                out[o] = (at(near[k], line, sa) * (1 - m) + at(far[k], line, sa) * m) * g
                out[o + 1] = (at(near[k], line, sb) * (1 - m) + at(far[k], line, sb) * m) * g
            } }
        }
        if let prev, prev.count == out.count {
            var diff: Float = 0
            for i in 0..<out.count { diff += abs(out[i] - prev[i]) }
            diff /= Float(out.count)
            if diff < cut {   // 切镜头直接跟新帧；小变化才平滑
                var moved: Float = 0
                for i in 0..<out.count {
                    out[i] = prev[i] * smooth + out[i] * (1 - smooth)
                    moved = max(moved, abs(out[i] - prev[i]))
                }
                if moved < still { return Result(sideways: sideways, near: nil, far: nil, acc: prev) }
            }
        }
        // 按屏幕方向排好像素：左 / 上那块贴画面的一侧在右 / 下
        let iw = sideways ? side : lines, ih = sideways ? lines : side
        var a = [UInt8](repeating: 255, count: iw * ih * 4), b = a
        func put(_ buf: inout [UInt8], _ col: Int, _ row: Int, _ line: Int, _ x: Int, _ which: Int) {
            let d = (row * iw + col) * 4
            for k in 0..<3 { buf[d + k] = UInt8(max(0, min(255, out[((line * side + x) * 3 + k) * 2 + which]))) }
        }
        for line in 0..<lines { for x in 0..<side {
            if sideways {
                put(&a, side - 1 - x, line, line, x, 0)
                put(&b, x, line, line, x, 1)
            } else {
                put(&a, line, side - 1 - x, line, x, 0)
                put(&b, line, x, line, x, 1)
            }
        } }
        func image(_ buf: [UInt8]) -> CGImage? {
            guard let p = CGDataProvider(data: Data(buf) as CFData) else { return nil }
            return CGImage(width: iw, height: ih, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: iw * 4, space: cs,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                           provider: p, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        return Result(sideways: sideways, near: image(a), far: image(b), acc: out)
    }

    /// 可分离均值模糊，多遍近似高斯；边缘按最近像素延伸
    private static func blur(_ img: inout [[Float]], _ w: Int, _ h: Int, radius: Int, passes: Int) {
        let span = Float(2 * radius + 1)
        var tmp = [Float](repeating: 0, count: w * h)
        for c in 0..<img.count {
            for _ in 0..<passes {
                for y in 0..<h {
                    let row = y * w
                    var sum: Float = 0
                    for i in -radius...radius { sum += img[c][row + min(w - 1, max(0, i))] }
                    for x in 0..<w {
                        tmp[row + x] = sum / span
                        sum += img[c][row + min(w - 1, x + radius + 1)] - img[c][row + max(0, x - radius)]
                    }
                }
                for x in 0..<w {
                    var sum: Float = 0
                    for i in -radius...radius { sum += tmp[min(h - 1, max(0, i)) * w + x] }
                    for y in 0..<h {
                        img[c][y * w + x] = sum / span
                        sum += tmp[min(h - 1, y + radius + 1) * w + x] - tmp[max(0, y - radius) * w + x]
                    }
                }
            }
        }
    }
}


/// 合成模式（AMBONE）：在后台把整屏环境光画进一张小图（每 4pt 一个像素），屏幕上一层放大显示。
/// 层次同原来的叠层：黑底 → 光晕（0.4，黑边方向往屏幕边淡出）→ 压暗 → 黑边延展 / 倒影。
enum DYAmbientCompose {
    struct Geo { let video: CGRect; let sideways: Bool; let a: CGRect; let b: CGRect }
    static let ptPerPx: CGFloat = CGFloat(Double(ProcessInfo.processInfo.environment["DOUDUO_AMBPT"] ?? "") ?? 4)
    private static let cs = CGColorSpaceCreateDeviceRGB()
    private static func black(_ a: CGFloat) -> CGColor { CGColor(colorSpace: cs, components: [0, 0, 0, a])! }
    private static func white(_ a: CGFloat) -> CGColor { CGColor(colorSpace: cs, components: [1, 1, 1, a])! }
    private static let edgeFade = CGGradient(colorsSpace: cs, colors: [black(1), black(0)] as CFArray, locations: [0, 1])!
    private static let mirrorFade = CGGradient(colorsSpace: cs, colors: [white(0.4), white(0.12), white(0)] as CFArray, locations: [0, 0.4, 1])!

    static func render(size: CGSize, geo: Geo?, glow: CGImage?, near: CGImage?, far: CGImage?, mirror: CGImage?, dim: CGFloat) -> CGImage? {
        guard size.width > 1, size.height > 1 else { return nil }
        let W = max(8, Int((size.width / ptPerPx).rounded(.up))), H = max(8, Int((size.height / ptPerPx).rounded(.up)))
        // 每通道 16 位：光晕压暗 + 往外淡出叠在一起后暗部只剩几十级，8 位放大到屏幕会出台阶 / 方块
        let deep = ProcessInfo.processInfo.environment["DOUDUO_AMB8"] == nil
        guard let ctx = CGContext(data: nil, width: W, height: H, bitsPerComponent: deep ? 16 : 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: deep ? CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder16Little.rawValue
                                                   : CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(black(1))
        ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))
        // 换成 UIKit 坐标：左上原点、单位 pt
        ctx.translateBy(x: 0, y: CGFloat(H))
        ctx.scaleBy(x: CGFloat(W) / size.width, y: -CGFloat(H) / size.height)
        let full = CGRect(origin: .zero, size: size)
        func draw(_ img: CGImage, in r: CGRect, flipX: Bool = false, flipY: Bool = false) {
            ctx.saveGState()
            ctx.translateBy(x: r.midX, y: r.midY)
            ctx.scaleBy(x: flipX ? -1 : 1, y: flipY ? 1 : -1)
            ctx.draw(img, in: CGRect(x: -r.width / 2, y: -r.height / 2, width: r.width, height: r.height))
            ctx.restoreGState()
        }
        func fade(_ g: CGGradient, in r: CGRect, from: CGPoint, to: CGPoint) {
            ctx.saveGState()
            ctx.clip(to: r)
            ctx.drawLinearGradient(g, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            ctx.restoreGState()
        }
        if let glow {
            let ia = CGFloat(glow.width) / CGFloat(max(glow.height, 1)), sa = size.width / size.height
            let r = ia > sa
                ? CGRect(x: (size.width - size.height * ia) / 2, y: 0, width: size.height * ia, height: size.height)
                : CGRect(x: 0, y: (size.height - size.width / ia) / 2, width: size.width, height: size.width / ia)
            ctx.saveGState(); ctx.setAlpha(0.4); draw(glow, in: r); ctx.restoreGState()
            // 光晕沿黑边方向从画面边缘淡到屏幕边（同原来的 spread 遮罩）：盖一层由不透明到透明的黑
            if let g = geo {
                let v = g.video
                if g.sideways {
                    fade(edgeFade, in: CGRect(x: 0, y: 0, width: v.minX, height: size.height), from: CGPoint(x: 0, y: 0), to: CGPoint(x: v.minX, y: 0))
                    fade(edgeFade, in: CGRect(x: v.maxX, y: 0, width: size.width - v.maxX, height: size.height), from: CGPoint(x: size.width, y: 0), to: CGPoint(x: v.maxX, y: 0))
                } else {
                    fade(edgeFade, in: CGRect(x: 0, y: 0, width: size.width, height: v.minY), from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0, y: v.minY))
                    fade(edgeFade, in: CGRect(x: 0, y: v.maxY, width: size.width, height: size.height - v.maxY), from: CGPoint(x: 0, y: size.height), to: CGPoint(x: 0, y: v.maxY))
                }
            }
        }
        ctx.setFillColor(black(dim))
        ctx.fill(full)
        guard let g = geo else { return ctx.makeImage() }
        if let mirror {
            // 倒影：整帧按画面大小翻转贴进黑边，贴画面一侧 0.4，往外淡到 0
            let v = g.video
            for (rect, first) in [(g.a, true), (g.b, false)] where rect.width >= 2 && rect.height >= 2 {
                let r: CGRect, inner: CGPoint, outer: CGPoint
                if g.sideways {
                    r = CGRect(x: first ? rect.maxX - v.width : rect.minX, y: rect.minY, width: v.width, height: v.height)
                    inner = CGPoint(x: first ? rect.maxX : rect.minX, y: 0); outer = CGPoint(x: first ? rect.minX : rect.maxX, y: 0)
                } else {
                    r = CGRect(x: rect.minX, y: first ? rect.maxY - v.height : rect.minY, width: v.width, height: v.height)
                    inner = CGPoint(x: 0, y: first ? rect.maxY : rect.minY); outer = CGPoint(x: 0, y: first ? rect.minY : rect.maxY)
                }
                ctx.saveGState()
                ctx.clip(to: rect)
                ctx.beginTransparencyLayer(auxiliaryInfo: nil)
                draw(mirror, in: r, flipX: g.sideways, flipY: !g.sideways)
                ctx.setBlendMode(.destinationIn)
                ctx.drawLinearGradient(mirrorFade, start: inner, end: outer, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                ctx.endTransparencyLayer()
                ctx.restoreGState()
            }
        } else {
            if let near, g.a.width >= 2, g.a.height >= 2 { draw(near, in: g.a) }
            if let far, g.b.width >= 2, g.b.height >= 2 { draw(far, in: g.b) }
        }
        return ctx.makeImage()
    }
}

private final class DYAmbientTick: NSObject {
    weak var view: DYAmbientFrameView?
    init(_ v: DYAmbientFrameView) { view = v }
    @objc func tick() { view?.tick() }
}

