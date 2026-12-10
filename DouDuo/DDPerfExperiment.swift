import Foundation

/// 性能对照开关。没设环境变量时两套都是关的，正式包行为不变。
/// DOUDUO_PERF_OFF=RING,AMBIENT,DANMAKU 关掉对应的逐帧工作
/// DOUDUO_PERF_TRY=SIGNFREEZE,SIGNTINY 打开签名页冻结或缩到 1x1
enum DDPerfExperiment {
    static func off(_ name: String) -> Bool {
        (ProcessInfo.processInfo.environment["DOUDUO_PERF_OFF"] ?? "").split(separator: ",").contains(Substring(name))
    }

    static func on(_ name: String) -> Bool {
        (ProcessInfo.processInfo.environment["DOUDUO_PERF_TRY"] ?? "").split(separator: ",").contains(Substring(name))
    }
}
