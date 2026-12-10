import Foundation
import Darwin
import UIKit

/// 程序内性能采样：启动环境变量 DOUDUO_GPUPROBE=1 时每秒写一行 DDGPU 到 ddlog。
/// dev = 整机 GPU 占用（IOAccelerator 的 Device Utilization %，同 Instruments 图形仪表那一项，包含系统合成）
/// task = 本进程自己提交的 GPU 时间（毫秒 / 秒），cpu = 本进程 CPU（% 单核）
/// 不依赖连线和外部采样器；没设变量时不启动。
enum DDGPUProbe {
    private typealias MatchFn = @convention(c) (UnsafePointer<CChar>) -> Unmanaged<CFMutableDictionary>?
    private typealias GetServicesFn = @convention(c) (mach_port_t, CFDictionary, UnsafeMutablePointer<io_iterator_t>) -> kern_return_t
    private typealias NextFn = @convention(c) (io_iterator_t) -> io_object_t
    private typealias PropFn = @convention(c) (io_object_t, CFString, CFAllocator?, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias ReleaseFn = @convention(c) (io_object_t) -> kern_return_t
    typealias io_iterator_t = mach_port_t
    typealias io_object_t = mach_port_t

    private static var timer: DispatchSourceTimer?
    private static var lastTask: UInt64 = 0
    private static var lastCPU: Double = 0
    private static var lastWall: Double = 0
    private static var startWall: Double = 0
    /// DOUDUO_SNAP=<秒>：启动后这么多秒把整窗截一张 Documents/ddsnap.png（视频层截不进去，环境光等 UIKit 层能截到）
    private static var snapAt = Double(ProcessInfo.processInfo.environment["DOUDUO_SNAP"] ?? "") ?? 0

    private static func snapshot() {
        DispatchQueue.main.async {
            guard let win = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: \.isKeyWindow) else { return }
            let img = UIGraphicsImageRenderer(bounds: win.bounds).image { _ in
                win.drawHierarchy(in: win.bounds, afterScreenUpdates: false)
            }
            let u = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddsnap.png")
            try? img.pngData()?.write(to: u)
            DYLiveModel.log("DDGPU snap saved")
        }
    }

    static func startIfAsked() {
        guard ProcessInfo.processInfo.environment["DOUDUO_GPUPROBE"] == "1" || snapAt > 0, timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "douduo.gpuprobe", qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { sample() }
        timer = t
        t.resume()
        DYLiveModel.log("DDGPU probe start")
    }

    private static func sample() {
        let wall = CACurrentMediaTimeSafe()
        if snapAt > 0, startWall > 0, wall - startWall >= snapAt { snapAt = 0; snapshot() }
        if startWall == 0 { startWall = wall }
        let task = taskGPUNanos()
        var ts = timespec()
        clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts)
        let cpu = Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
        defer { lastTask = task; lastCPU = cpu; lastWall = wall }
        guard lastWall > 0 else { return }
        let dt = max(wall - lastWall, 0.001)
        let taskMs = Double(task &- lastTask) / 1e6 / dt
        let cpuPct = (cpu - lastCPU) / dt * 100
        let dev = deviceUtilization().map(String.init) ?? "-"
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        DYLiveModel.log(String(format: "DDGPU dev=%@ task=%.1fms cpu=%.1f 发热=%d", dev, taskMs, cpuPct, thermal))
    }

    private static func CACurrentMediaTimeSafe() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) + Double(ts.tv_nsec) / 1e9
    }

    /// TASK_POWER_INFO_V2.gpu_energy.task_gpu_utilisation（累计，纳秒）
    private static func taskGPUNanos() -> UInt64 {
        var info = task_power_info_v2()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_v2>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.gpu_energy.task_gpu_utilisation : 0
    }

    private static let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let iokit, let p = dlsym(iokit, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    /// IOAccelerator → PerformanceStatistics → "Device Utilization %"；读不到返回 nil
    private static func deviceUtilization() -> Int? {
        guard let match = sym("IOServiceMatching", MatchFn.self),
              let get = sym("IOServiceGetMatchingServices", GetServicesFn.self),
              let next = sym("IOIteratorNext", NextFn.self),
              let prop = sym("IORegistryEntryCreateCFProperty", PropFn.self),
              let release = sym("IOObjectRelease", ReleaseFn.self),
              // IOServiceGetMatchingServices 会吃掉这一份引用，这里不能再 release（之前 takeRetained 双重释放崩了）
              let dict = match("IOAccelerator")?.takeUnretainedValue() else { return nil }
        var it: io_iterator_t = 0
        guard get(0, dict, &it) == KERN_SUCCESS else { return nil }
        defer { _ = release(it) }
        var best: Int?
        while case let entry = next(it), entry != 0 {
            defer { _ = release(entry) }
            guard let raw = prop(entry, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
                  let stats = raw as? [String: Any] else { continue }
            if let v = stats["Device Utilization %"] as? Int { best = max(best ?? 0, v) }
            else if let v = stats["GPU Activity(%)"] as? Int { best = max(best ?? 0, v) }
        }
        return best
    }
}
