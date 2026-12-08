import Foundation
import UIKit

/// 诊断日志导出：把 Documents/ddlog.txt 加上环境头，只保留最近若干行，
/// 生成一个可以直接分享的文件（微信 / 邮件 / AirDrop 都行）。
///
/// 日志本身在写入时就不含 cookie / token / 完整 URL，这里再补一层裁剪，
/// 避免几十万行导致分享失败。
@MainActor
enum DYDiagnosticsExport {
    /// 只带最近这么多行：够覆盖一次复现，又不至于几十 MB 发不出去。
    static let maxLines = 12_000

    static func makeFile() async -> URL? {
        let header = makeHeader()
        return await Task.detached(priority: .utility) { write(header) }.value
    }

    private static func makeHeader() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let device = UIDevice.current
        let stamp = ISO8601DateFormatter().string(from: Date())
        return """
        # DouDuo 诊断日志
        # 版本: \(version) (\(build))
        # 系统: \(device.systemName) \(device.systemVersion)
        # 机型: \(deviceModel)
        # 导出时间: \(stamp)
        # 说明: 只带最近 \(maxLines) 行；不含登录凭据。
        # 复现步骤:

        """
    }

    private static var deviceModel: String {
        var info = utsname()
        uname(&info)
        return Mirror(reflecting: info.machine).children.reduce(into: "") { out, field in
            guard let value = field.value as? Int8, value != 0 else { return }
            out.append(Character(UnicodeScalar(UInt8(value))))
        }
    }

    nonisolated private static func write(_ header: String) -> URL? {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let log = docs.appendingPathComponent("ddlog.txt")
        let raw = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        var lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.count > maxLines { lines = Array(lines.suffix(maxLines)) }
        let out = header + lines.joined(separator: "\n") + "\n"

        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmmss"
        let name = "DouDuo-diagnostics-" + df.string(from: Date()) + ".txt"
        let url = fm.temporaryDirectory.appendingPathComponent(name)
        do {
            try out.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }
}
