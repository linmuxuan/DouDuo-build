import SwiftUI
import UIKit

/// 我们的官方抖音号（關於页用）。抖多 / 果多 / 音多三个 App 同一份，改资料只改这里。
enum ODDouyinAccount {
    static let name = "無為"
    static let id = "102071606"
    static let uid = "59242987601"
    static let secUID = "MS4wLjABAAAAngpQC5c8sepqe-05JX9zV8agpTy34e9rOeLOLUGIWZQ"
    static let slogan = "使用教程、新功能都先在这里发"

    static var appURL: URL { URL(string: "snssdk1128://user/profile/\(uid)")! }
    static var webURL: URL { URL(string: "https://www.douyin.com/user/\(secUID)")! }

    /// App 自己能打开抖音主页时接这里（抖多 = 在抖多里打开作者页）。
    @MainActor static var openInApp: ((String) -> Void)?

    /// 抖多里直接用自己的作者页；其他 App 先拉起抖音 App 的主页，没装抖音就打开网页版主页。
    @MainActor static func open() {
        if let openInApp { openInApp(secUID); return }
        UIApplication.shared.open(appURL, options: [:]) { ok in
            if !ok { UIApplication.shared.open(webURL) }
        }
    }
}

/// 關於页里的抖音卡：抖音色图标 + 名字 + 抖音号 + 「去关注」，点整行跳我们抖音；长按复制抖音号。
struct ODDouyinAccountRow: View {
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    @State private var copied = false

    var body: some View {
        Button { ODDouyinAccount.open() } label: {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.black)
                    Image(systemName: "music.note").font(.system(size: 16, weight: .heavy))
                        .foregroundStyle(Color(red: 0.15, green: 0.95, blue: 0.93)).offset(x: -1, y: -1)
                    Image(systemName: "music.note").font(.system(size: 16, weight: .heavy))
                        .foregroundStyle(Color(red: 1.0, green: 0.17, blue: 0.33)).offset(x: 1, y: 1).blendMode(.screen)
                }
                .frame(width: 29, height: 29)
                VStack(alignment: .leading, spacing: 2) {
                    Text("抖音 · \(ODDouyinAccount.name)").font(.body).foregroundStyle(titleColor)
                    Text(copied ? "抖音号已复制" : "抖音号 \(ODDouyinAccount.id)")
                        .font(.footnote).foregroundStyle(subtitleColor).lineLimit(1)
                }
                Spacer(minLength: 6)
                Text("去关注").font(.footnote.weight(.bold)).foregroundStyle(.white)
                    .padding(.horizontal, 11).padding(.vertical, 5)
                    .background(Color(red: 1.0, green: 0.17, blue: 0.33), in: Capsule())
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("复制抖音号", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = ODDouyinAccount.id
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            }
            Button("打开网页版", systemImage: "safari") { UIApplication.shared.open(ODDouyinAccount.webURL) }
        }
        .accessibilityIdentifier("about.douyin")
    }
}

/// 同系列 App 清单（关于页「我们的其他 App」用）。抖多 / 果多 / 音多三个 App 同一份文案，各自不列自己。
enum ODFamilyApp: CaseIterable, Identifiable {
    case yinduo, douduo, guoduo, guoduoTV, oneduo

    var id: Self { self }
    var name: String {
        switch self {
        case .yinduo: "音多 YinDuo"
        case .douduo: "抖多 DouDuo"
        case .guoduo: "果多 GuoDuo"
        case .guoduoTV: "果多 TV"
        case .oneduo: "一键签 OneDuo"
        }
    }
    var blurb: String {
        switch self {
        case .yinduo: "音乐本无门户，多平台聚合（iPhone）"
        case .douduo: "第三方抖音客户端"
        case .guoduo: "红果短剧客户端"
        case .guoduoTV: "安卓电视版"
        case .oneduo: "电脑一键签名装机"
        }
    }
    var iconAsset: String {
        switch self {
        case .yinduo: "FamilyYinDuo"
        case .douduo: "FamilyDouDuo"
        case .guoduo, .guoduoTV: "FamilyGuoDuo"
        case .oneduo: "FamilyOneDuo"
        }
    }
    var url: URL {
        switch self {
        case .yinduo: URL(string: "https://github.com/81199000/YinDuo")!
        case .douduo: URL(string: "https://github.com/81199000/DouDuo")!
        case .guoduo: URL(string: "https://github.com/81199000/GuoDuo")!
        case .guoduoTV: URL(string: "https://github.com/81199000/GuoDuo-TV")!
        case .oneduo: URL(string: "https://github.com/81199000/OneDuo")!
        }
    }
    /// 清单里排第一个的其他 App（UI 测试用 about.family 定位这一行）
    var firstOther: ODFamilyApp { Self.allCases.first { $0 != self }! }
    static let downloadURL = URL(string: "https://oneduo.app")!
}

/// 关于页「我们的其他 App」里的行：App 图标圆角小图 + 名字 + 一句话，点开仓库；末行是官网全部下载。
struct ODFamilyAppsRows: View {
    let exclude: ODFamilyApp
    var titleColor: Color = .primary
    var subtitleColor: Color = .secondary
    var chevronColor: Color = Color(uiColor: .tertiaryLabel)
    @Environment(\.openURL) private var openURL

    var body: some View {
        ForEach(ODFamilyApp.allCases.filter { $0 != exclude }) { app in
            Button { openURL(app.url) } label: {
                row(icon: Image(app.iconAsset).resizable(), title: app.name, subtitle: app.blurb)
            }
            .accessibilityIdentifier(app == exclude.firstOther ? "about.family" : "about.family.\(app.iconAsset)")
        }
        Button { openURL(ODFamilyApp.downloadURL) } label: {
            row(icon: Image("FamilyOneDuo").resizable(), title: "全部下载", subtitle: "oneduo.app")
        }
        .accessibilityIdentifier("about.family.download")
    }

    private func row(icon: Image, title: String, subtitle: String) -> some View {
        HStack(spacing: 14) {
            icon.scaledToFill()
                .frame(width: 29, height: 29)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body).foregroundStyle(titleColor)
                Text(subtitle).font(.footnote).foregroundStyle(subtitleColor)
            }
            Spacer(minLength: 8)
            Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(chevronColor)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}
