import Foundation
import SwiftUI
import UIKit

/// 一个「每天要续火花」的会话。只存会话 id（imapi 里的原值，不带 `conversation:` 前缀）和当时的名字，
/// 名字只用于设置页显示，改了名也不影响发送——发送永远按 id 找会话。
struct DYStreakTarget: Codable, Identifiable, Equatable {
    let id: String
    var name: String
}

/// 每日自动续火花（v16）。
///
/// 规则只有一条：对设置页里选中的那一个单聊，每天发一条，且必须是「服务端有这条 + 对方看得到」才算成功。
///
/// 与 2.2.0 的差别，都是为了「真能发出去」：
/// - 幂等键 = 账号 uid + 会话 id + 本地日期，**只在确认送达后落盘**；2.2.0 是内存里的 `lastRunDay`，
///   而且在真正发送**之前**就置位，第一次尝试撞上「网页票据还没就绪」就当天再也不试。
/// - 失败按 30s / 2min / 10min 退避重试，只有把「今天已经聊过（对方可见）」或「已送达」当成功。
/// - 冷启动也补做：SwiftUI 的 scenePhase 初值就是 .active 时不会触发 onChange，
///   只挂 onChange 等于没有启动补发（2.2.0 真机现象）。
/// - 对方 uid 解析不出来时不再「兜底放过」报成功，而是判未送达、等下一轮。
/// - 目标只选一个会话，界面只留「开关 / 选会话 / 立即续一次」。
///
/// 发送走 `DYNativeIM.sendTextReceipt`（经隐藏私信网页签名直发），再用 `deliveryState` 以
/// `s:visible` 名单核对对方可见。日志统一带 `reason=`，方便真机导出诊断后直接筛。
@MainActor
final class DYStreakKeeper: ObservableObject {
    static let shared = DYStreakKeeper()

    private enum Keys {
        static let enabled = "douduo_streak_auto_v2"
        static let text = "douduo_streak_text_v2"
        static let targets = "douduo_streak_targets_v2"
        static let target = "douduo_streak_target_v2"
        static let done = "douduo_streak_done_v2"
        // 2.2.0 的键：只读一次做迁移，之后不再写
        static let legacyTargets = "douduo_streak_targets_v1"
        static let legacyText = "douduo_streak_text_v1"
    }

    static let defaultText = "打个卡"
    /// 失败退避：30s / 2min / 10min。三步走完当天不再自动重试，回前台/重启仍会补一次。
    static let retryBackoff: [TimeInterval] = [30, 120, 600]

    @Published private(set) var enabled: Bool
    @Published var text: String { didSet { defaults.set(text, forKey: Keys.text) } }
    /// 多选：设置页里选中的会话（可多个），逐个 tick 发送
    @Published private(set) var targets: [DYStreakTarget] = []
    /// 设置页里可选的会话（读接口现拉，缓存只用来兜名字）
    @Published private(set) var choices: [DYStreakTarget] = []
    @Published private(set) var running = false
    /// 最近一次执行的结果，给设置页看（不落盘）
    @Published private(set) var lastResult: String?

    private let defaults = UserDefaults.standard
    /// 零点定时器。App 进后台就取消，回前台按「下一次设定时刻」重排。
    private var scheduled: Task<Void, Never>?
    /// 失败退避的定时器；成功或换天即取消。
    private var retryTask: Task<Void, Never>?
    private var retryAt: Date?
    private var failures = 0
    private var day = ""
    /// 冷启动只补做一次，避免每个视图重建都触发
    private var bootstrapped = false

    private init() {
        enabled = defaults.object(forKey: Keys.enabled) as? Bool ?? false
        text = defaults.string(forKey: Keys.text)
            ?? defaults.string(forKey: Keys.legacyText)
            ?? Self.defaultText
        if let data = defaults.data(forKey: Keys.targets),
           let stored = try? JSONDecoder().decode([DYStreakTarget].self, from: data) {
            targets = stored
        } else {
            targets = []
        }
        // 2.2.0 是单目标，迁移到多选数组，保证开关状态与目标不断档
        if targets.isEmpty, let data = defaults.data(forKey: Keys.target),
           let single = try? JSONDecoder().decode(DYStreakTarget.self, from: data) {
            targets = [single]
            if let encoded = try? JSONEncoder().encode(targets) { defaults.set(encoded, forKey: Keys.targets) }
        }
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: Keys.enabled)
        if value { scheduleNextRun() } else { cancelNextRun() }
    }

    // MARK: - 选中的会话（只一个）

    func isSelected(_ conversationID: String) -> Bool {
        targets.contains { $0.id == conversationID }
    }

    /// 点同一个＝取消，点别的＝加入。多选：对选中的多个会话都自动续火花。
    func select(_ choice: DYStreakTarget) {
        if let idx = targets.firstIndex(where: { $0.id == choice.id }) {
            targets.remove(at: idx)
        } else {
            targets.append(choice)
        }
        if let data = try? JSONEncoder().encode(targets) {
            defaults.set(data, forKey: Keys.targets)
        } else {
            defaults.removeObject(forKey: Keys.targets)
        }
        scheduleNextRun()
    }

    /// 会话候选：优先现拉私信列表（不依赖「信息页打开过」），失败再退本地缓存。
    func loadChoices() async {
        var cached: [DYStreakTarget] = []
        var names: [String: String] = [:]
        for row in DYMessageCache.shared.snapshot.conversations where row.kind == 1 || row.kind == 2 {
            let id = Self.rawID(row.id)
            names[id] = row.name
            cached.append(DYStreakTarget(id: id, name: row.name))
        }
        do {
            let list = try await DYNativeIM.shared.loadConversations(maxPages: 3)
            var seen = Set<String>()
            let live = list.filter { ($0.type == 1 || $0.type == 2) && seen.insert($0.id).inserted }.map { c in
                DYStreakTarget(id: c.id, name: c.name.isEmpty ? (names[c.id] ?? "会话 \(c.id.suffix(6))") : c.name)
            }
            choices = live.isEmpty ? cached : live
            DYLiveModel.log("DDSTREAK reason=choices live=\(live.count) cached=\(cached.count)")
        } catch {
            choices = cached
            DYLiveModel.log("DDSTREAK reason=fail stage=choices cached=\(cached.count) err=\(error.localizedDescription)")
        }
        // 名字刷新回来以后，把已选目标的古字也跟一遍
        for i in targets.indices {
            if let hit = choices.first(where: { $0.id == targets[i].id }), hit.name != targets[i].name {
                targets[i] = hit
            }
        }
        if let data = try? JSONEncoder().encode(targets) { defaults.set(data, forKey: Keys.targets) }
    }

    /// 缓存里的行 id 带 `conversation:` 前缀，imapi 的会话 id 不带
    static func rawID(_ id: String) -> String {
        id.hasPrefix("conversation:") ? String(id.dropFirst("conversation:".count)) : id
    }

    // MARK: - 定时与补发

    /// 排下一次零点（00:00:03）。App 串后台时 Task 会被冻结，所以进后台取消、回前台重排。
    func scheduleNextRun() {
        guard enabled else { return }
        scheduled?.cancel()
        scheduled = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                let now = Date()
                let when = DateComponents(hour: 0, minute: 0, second: 3)
                guard let next = Calendar.current.nextDate(after: now, matching: when,
                                                           matchingPolicy: .nextTime) else { return }
                try? await Task.sleep(for: .seconds(max(1, next.timeIntervalSince(now))))
                guard !Task.isCancelled else { return }
                await self.tick(reason: "midnight")
            }
        }
    }

    func cancelNextRun() {
        scheduled?.cancel()
        scheduled = nil
    }

    /// 冷启动补做。SwiftUI 的 scenePhase 一开始就是 .active 时不会走 onChange，
    /// 2.2.0 只挂 onChange，于是「启动补发」永远不会执行。
    func bootstrap() async {
        guard !bootstrapped else { return }
        bootstrapped = true
        scheduleNextRun()
        // 等隐藏网页把票据/as_bogus 环境挂起来；等不到就由退避重试兜
        try? await Task.sleep(for: .seconds(2))
        await tick(reason: "launch")
    }

    /// 能发消息的凭证：原生票据（App 自己绑定密钥的账号）或有网页登录会话（sessionid）。
    /// 网页登录没有原生票据，但 sendViaPage 会现取身份令牌，不该被挡在门外。
    private func hasSendCredential() async -> Bool {
        if DYNativeTicket.hasTicket { return true }
        // 网页登录的 sessionid 在 WKWebView 的共享 cookie 里，不在 DYCookieJar（那是原生请求的 jar）。
        // 以前查错地方，明明登录了也判「需要先登录」。
        return await DYLoginState.hasSession()
    }

    /// 启动 / 回前台 / 零点 / 退避到点 都走这里。
    /// 顺序：开关 → 有目标 → 前台 → 原生私信开 → 今天没成功过 → 不在退避中 → 真发。
    func tick(reason: String = "auto") async {
        // 三个静默 return 是 2.2.0 最难查的地方：开关关着/没选会话/不在前台时什么日志都不留，
        // 真机上看起来就像「功能根本没跑」。这里各留一条 reason=，导日志就能直接分辨。
        guard enabled else {
            DYLiveModel.log("DDSTREAK reason=skip-off why=\(reason)")
            return
        }
        guard !targets.isEmpty else {
            DYLiveModel.log("DDSTREAK reason=skip-no-target why=\(reason)")
            return
        }
        guard !running else { return }
        guard UIApplication.shared.applicationState == .active else {
            DYLiveModel.log("DDSTREAK reason=skip-background why=\(reason)")
            return
        }
        // 发送能力检查：客户端本身发送信息的能力（原生私信 / 网页票据）
        guard DYNative.imSendEnabled else {
            lastResult = "需要打开原生私信"
            DYLiveModel.log("DDSTREAK reason=skip-im-off why=\(reason)")
            return
        }
        guard DYNative.enabled else {
            lastResult = "需要打开原生私信"
            DYLiveModel.log("DDSTREAK reason=skip-native-off why=\(reason)")
            return
        }
        // 发送能力检查[2]：没有登录态（selfUID=0）时，sendTextReceipt 里拿不到会话票据，直发会被当异常会话。
        guard DYNativeIM.shared.selfUID > 0 else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-uid-0 why=\(reason)")
            return
        }
        // 发送能力检查[3]：网页登录的账号没有「原生票据」，但私信本来就走
        // sendViaPage（隐藏签名页现取 identity token，日志 DDNATIVEIM identity via=page）。
        // 以前这里硬卡 DYNativeTicket.hasTicket，网页登录用户永远「网页票据未就绪」，一条也发不出去。
        // 只要求有登录会话；票据由发送时现取，取不到再按失败退避。
        guard await hasSendCredential() else {
            lastResult = "需要先登录"
            DYLiveModel.log("DDSTREAK reason=skip-no-session why=\(reason)")
            return
        }
        rollover()
        // 多选：逐个会话发送，每个独立幂等
        for t in targets {
            if hasSucceeded(t.id) {
                DYLiveModel.log("DDSTREAK reason=skip-done conv=\(t.id.suffix(6)) \(idKey(t.id))")
                continue
            }
            if let at = retryAt, Date() < at {
                DYLiveModel.log("DDSTREAK reason=skip-backoff conv=\(t.id.suffix(6)) wait=\(Int(at.timeIntervalSinceNow))")
                continue
            }
            await attempt(t, reason: reason)
        }
    }

    /// 设置页「立即续一次」。跳过零点时刻判断，但仍遵守「今天已确认送达就跳过」。
    func runNow() async {
        guard !running else { return }
        guard !targets.isEmpty else { lastResult = "还没有选择会话"; return }
        guard DYNative.imSendEnabled else { lastResult = "需要打开原生私信"; return }
        guard DYNative.enabled else { lastResult = "需要打开原生私信"; return }
        guard DYNativeIM.shared.selfUID > 0 else { lastResult = "需要先登录"; return }
        guard await hasSendCredential() else { lastResult = "需要先登录"; return }
        rollover()
        retryAt = nil
        // 多选：逐个发送
        for t in targets {
            await attempt(t, reason: "manual")
        }
    }

    private func attempt(_ t: DYStreakTarget, reason: String) async {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { lastResult = "先填要发的内容"; return }

        running = true
        defer { running = false }
        let conv = t.id.suffix(6)
        DYLiveModel.log("DDSTREAK reason=begin conv=\(conv) why=\(reason) len=\(body.count)")

        let list: [DYIMConversation]
        do {
            list = try await DYNativeIM.shared.loadConversations(maxPages: 4)
        } catch {
            backoff(t, why: "list \(error.localizedDescription)")
            return
        }
        let byID = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        guard let c = byID[t.id], c.type == 1 || c.type == 2 else {
            // 会话列表里没有（被删/被折叠到后面的页）：不是成功，等下一轮
            backoff(t, why: "not-in-list")
            return
        }
        // 陌生人「待回复」会话：对方回复或关注前只允许一条，再发会落进消息请求箱，主列表收不到。
        if c.type == 1, c.mode != 0, c.onlySystem {
            DYLiveModel.log("DDSTREAK reason=skip-pending-stranger conv=\(conv) mode=\(c.mode)")
            lastResult = "对方还没回过消息，今天先不发（避免落进消息请求箱）"
            retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
            return
        }

        let me = DYNativeIM.shared.selfUID
        guard me > 0 else {
            backoff(t, why: "self-uid-0")
            return
        }
        // 群聊没有「对方 uid」，送达按「服务端 status=0」算；单聊必须解析出对方，否则无从判定可见。
        let peer = c.type == 2 ? 0 : (c.peerUID > 0 ? c.peerUID : DYNativeIM.shared.peer(of: c.id))
        if c.type == 1, peer == 0 {
            backoff(t, why: "peer-unknown")
            return
        }

        let recent: [DYIMMessage]
        do {
            recent = try await DYNativeIM.shared.recentMessages(c, limit: 30)
        } catch {
            backoff(t, why: "recent \(error.localizedDescription)")
            return
        }
        let todayStart = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970 * 1000
        let mineToday = recent.filter { $0.sender == me && Double($0.createdMS) >= todayStart && !$0.isSystem }
        // 今天我方发过、而且**对方看得到** → 这条会话今天已经续上了。
        // status=1 / s:visible 只列自己 的幽灵消息不算，必须继续补发。
        if mineToday.contains(where: { $0.status == 0 && $0.visible(to: peer) }) {
            markSucceeded(t.id)
            failures = 0
            retryAt = nil
            lastResult = "今天已经发过，对方可见（不重复发）"
            DYLiveModel.log("DDSTREAK reason=skip-already-chatted conv=\(conv) visible=peer n=\(mineToday.count) \(idKey(t.id))")
            return
        }
        if !mineToday.isEmpty {
            DYLiveModel.log("DDSTREAK reason=phantom conv=\(conv) n=\(mineToday.count) status=\(mineToday.map { String($0.status) }.joined(separator: ","))")
        }

        let baseline = DYIMMessageBaseline(serverIDs: Set(recent.map(\.serverID)),
                                           clientIDs: Set(recent.map(\.clientID).filter { !$0.isEmpty }))
        var receipt: DYIMSendResult
        do {
            receipt = try await DYNativeIM.shared.sendTextReceipt(body, to: c.id, baseline: baseline)
        } catch {
            backoff(t, why: "send \(error.localizedDescription)")
            return
        }
        DYLiveModel.log("DDSTREAK reason=submitted conv=\(conv) server=\(receipt.serverID > 0) client=\(receipt.clientID.prefix(8))")

        var state = await DYNativeIM.shared.deliveryState(c, clientID: receipt.clientID, text: body,
                                                          since: receipt.sentAt, baseline: baseline, attempts: 4)
        if state == .missing {
            // 服务端查不到这条＝回执是假的：换新的 client_message_id 立即补一次（held 不补，免得发两条）
            DYLiveModel.log("DDSTREAK reason=retry conv=\(conv) why=missing")
            try? await Task.sleep(for: .seconds(3))
            do {
                receipt = try await DYNativeIM.shared.sendTextReceipt(body, to: c.id, baseline: baseline)
            } catch {
                backoff(t, why: "resend \(error.localizedDescription)")
                return
            }
            DYLiveModel.log("DDSTREAK reason=submitted conv=\(conv) server=\(receipt.serverID > 0) retry=1 client=\(receipt.clientID.prefix(8))")
            state = await DYNativeIM.shared.deliveryState(c, clientID: receipt.clientID, text: body,
                                                          since: receipt.sentAt, baseline: baseline, attempts: 4)
        }

        if state == .delivered {
            markSucceeded(t.id)
            failures = 0
            retryAt = nil
            lastResult = "已送达（对方可见）"
            DYLiveModel.log("DDSTREAK reason=delivered conv=\(conv) server=\(receipt.serverID > 0) \(idKey(t.id))")
        } else {
            let why = state.rawValue
            lastResult = state == .held ? "对方暂时看不到这条（审核/仅自己可见）" : "发送结果未确认"
            backoff(t, why: why)
        }
    }

    // MARK: - 幂等与退避

    /// 幂等键：账号 uid + 会话 id + 本地日期。只有确认送达（或确认对方已可见）才写。
    private func idKey(_ conversationID: String) -> String {
        "uid:\(DYNativeIM.shared.selfUID)|\(conversationID)|\(dayString())"
    }

    private func dayString(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f.string(from: date)
    }

    private func doneMap() -> [String: Any] {
        defaults.dictionary(forKey: Keys.done) ?? [:]
    }

    private func hasSucceeded(_ conversationID: String) -> Bool {
        doneMap()[idKey(conversationID)] != nil
    }

    private func markSucceeded(_ conversationID: String) {
        var map = doneMap()
        map[idKey(conversationID)] = Date().timeIntervalSince1970
        // 只保留最近 8 天，别让默认字典无限长
        let cutoff = dayString(Date().addingTimeInterval(-8 * 24 * 3600))
        var kept: [String: Any] = [:]
        for (key, value) in map {
            let parts = key.split(separator: "|")
            if parts.count < 3 || String(parts[2]) >= cutoff { kept[key] = value }
        }
        defaults.set(kept, forKey: Keys.done)
    }

    /// 换天：失败计数/退避清零
    private func rollover() {
        let now = dayString()
        if now != day {
            day = now
            failures = 0
            retryAt = nil
            retryTask?.cancel()
            retryTask = nil
        }
    }

    private func backoff(_ t: DYStreakTarget, why: String) {
        failures += 1
        let conv = t.id.suffix(6)
        guard failures <= Self.retryBackoff.count else {
            lastResult = "没发出去：今天不再自动重试（\(why)）"
            retryAt = Calendar.current.startOfDay(for: Date()).addingTimeInterval(24 * 3600)
            retryTask?.cancel()
            retryTask = nil
            DYLiveModel.log("DDSTREAK reason=fail conv=\(conv) stop=1 why=\(why) attempts=\(failures)")
            return
        }
        let delay = Self.retryBackoff[failures - 1]
        retryAt = Date().addingTimeInterval(delay)
        lastResult = "未确认送达，\(Int(delay)) 秒后重试（\(why)）"
        DYLiveModel.log("DDSTREAK reason=fail conv=\(conv) why=\(why) attempt=\(failures) next=\(Int(delay))s")
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.retryAt = nil
            await self.tick(reason: "retry-\(self.failures)")
        }
    }
}