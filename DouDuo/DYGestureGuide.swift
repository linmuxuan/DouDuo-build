import SwiftUI

/// 首页手势说明：第一次进首页弹一次，点「知道了」或点空白处关掉，以后不再弹。
/// 记在本机 UserDefaults（key 带版本号，以后手势再改可以换个 key 重新提示一次）。
enum DYGestureGuide {
    static let shownKey = "douyin_gesture_guide_v1"

    struct Item: Identifiable, Equatable {
        let id: String
        let symbol: String
        let title: String
        let detail: String
    }

    /// 双指滑动 + 双指捏合（铺满）。文案只写怎么做、做了什么。
    /// channels：当前界面左右滑的分类顺序（经典和默认不一样），文案照着它写。
    static func items(channels: [String]) -> [Item] {
        [
            Item(id: "up", symbol: "arrow.up", title: "双指上滑", detail: "打开这条视频作者的主页"),
            Item(id: "down", symbol: "arrow.down", title: "双指下滑", detail: "进入 / 退出沉浸；在作者主页里是收起主页"),
            Item(id: "side", symbol: "arrow.left.arrow.right", title: "双指左右滑",
                 detail: "按「" + channels.joined(separator: " · ") + "」切换分类"),
            Item(id: "pinch", symbol: "arrow.up.left.and.arrow.down.right", title: "双指捏合",
                 detail: "两指张开铺满全屏，捏拢恢复完整画面"),
        ]
    }

    /// 测试 / 截图可以用环境变量强制显示或跳过
    static func shouldShow(stored: Bool, env: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        if env["DOUDUO_GESTURE_GUIDE"] == "1" { return true }
        if env["DOUDUO_GESTURE_GUIDE"] == "0" { return false }
        return !stored
    }
}

/// 盖在首页上的说明卡。只在首页（推荐 / 关注 / 直播列表）挂，不进直播间、搜索等。
struct DYGestureGuideOverlay: ViewModifier {
    var eligible: Bool
    var channels: [String]
    @AppStorage(DYGestureGuide.shownKey) private var shown = false
    @State private var visible = false

    func body(content: Content) -> some View {
        content
            .overlay {
                if visible {
                    DYGestureGuideCard(items: DYGestureGuide.items(channels: channels), onDone: dismiss)
                        .transition(.opacity)
                        .zIndex(10)
                }
            }
            .task(id: eligible) {
                guard eligible, DYGestureGuide.shouldShow(stored: shown) else { return }
                // 等首页第一条视频起来再弹，不和启动动画抢
                try? await Task.sleep(for: .seconds(1.2))
                guard eligible, !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.25)) { visible = true }
            }
    }

    private func dismiss() {
        shown = true
        withAnimation(.easeOut(duration: 0.2)) { visible = false }
    }
}

private struct DYGestureGuideCard: View {
    let items: [DYGestureGuide.Item]
    let onDone: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: onDone)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 16) {
                Text("手势说明")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                ForEach(items) { item in
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: item.symbol)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(Circle().fill(.white.opacity(0.16)))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            Text(item.detail).font(.footnote).foregroundStyle(.white.opacity(0.75))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("douyin.gestureGuide.\(item.id)")
                }
                Button(action: onDone) {
                    Text("知道了")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white.opacity(0.92))
                .foregroundStyle(.black)
                .accessibilityIdentifier("douyin.gestureGuide.done")
            }
            .padding(22)
            .frame(maxWidth: 360)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.ultraThinMaterial))
            .environment(\.colorScheme, .dark)
            .padding(.horizontal, 28)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("douyin.gestureGuide")
        }
    }
}

extension View {
    /// 首页挂上首次手势说明。eligible = 当前确实停在首页（没盖着搜索 / 设置 / 直播间等）。
    func dyGestureGuide(eligible: Bool, channels: [String]) -> some View {
        modifier(DYGestureGuideOverlay(eligible: eligible, channels: channels))
    }
}
